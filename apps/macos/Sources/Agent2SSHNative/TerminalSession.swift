import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class TerminalSession: Identifiable {
    private enum Phase { case opening, attached, draining, closed }

    enum FileAvailability: Equatable {
        case available, disconnected, attaching, serviceUnavailable, unsupported, restricted, attachmentUnavailable, localShell

        var help: String {
            switch self {
            case .available: L("当前终端的文件  ⌘⇧F")
            case .disconnected: L("SSH 已断开。重新连接后可浏览远端文件。")
            case .attaching: L("正在连接终端并加载文件附件…")
            case .serviceUnavailable: L("服务不可用")
            case .unsupported: L("当前 daemon 不提供终端文件管理")
            case .localShell: L("浏览本机文件，或选择 SSH 目标传输文件。")
            case .restricted: L("当前服务权限不允许通过终端管理文件。")
            case .attachmentUnavailable: L("终端文件附件不可用。请重新连接后重试。")
            }
        }
    }

    private enum Issue {
        case localized(LocalizedStringValue)
        case raw(String)
    }

    let id = UUID()
    enum Target {
        case ssh(Host)
        case local
        case namedEnvironment(String)
        case container(Host)

        static func localShell(_ id: String) -> Self {
            id == "local" ? .local : .namedEnvironment(id)
        }
    }
    let target: Target
    private(set) var shell: String?
    private(set) var launchDirectory: URL?
    var initialLocalDirectory: URL? {
        guard isLocalShell, isAttached else { return nil }
        return localDirectoryHint ?? launchDirectory
    }
    var localEnvironmentID: String? {
        switch target {
        case .local: "local"
        case .namedEnvironment(let id): id
        case .ssh, .container: nil
        }
    }
    var isLocalShell: Bool { localEnvironmentID != nil }
    var sshHost: String? { if case .ssh(let host) = target { host.name } else { nil } }
    var executionTarget: SingleTarget {
        switch target {
        case .local: return .local
        case .namedEnvironment(let id): return .namedEnvironment(id)
        case .ssh(let profile):
            let target = SingleTarget.host(profile.name)
            return target.hostField == nil ? .unselected : target
        case .container: return .unselected
        }
    }
    let number: Int
    struct RecoveryIntent {
        let route: String?
        let remoteInstance: String?
    }
    private(set) var recoveryIntent: RecoveryIntent?
    var recoveryRouteDigest: String?
    var recoveryRemoteInstance: String?
    private var boundRoute: RemoteEditorRoutePayload?

    func matchesBoundRoute(_ route: SharedHostRoute) -> Bool {
        (isOpening || isAttached) && matches(route.host) && boundRoute == RemoteEditorRoutePayload(route: route)
    }

    var host: String {
        switch target {
        case .local: "local"
        case .namedEnvironment(let id): id
        case .ssh(let profile), .container(let profile): profile.name
        }
    }
    var displayHost: String {
        if let id = localEnvironmentID {
            return [L("本机"), id == "local" ? nil : id, shell ?? "Shell"].compactMap { $0 }.joined(separator: " · ")
        }
        if let sshHost, sshHost == "local" || sshHost.hasPrefix("local:") { return "SSH · \(sshHost)" }
        return host
    }
    var title: String { number == 1 ? displayHost : "\(displayHost) · \(number)" }
    var sessionDetail: String { L("\(displayHost) · 会话 \(number)") }
    var accessibilityTitle: String { isLocalShell ? title : L("SSH 终端 \(title)") }
    var address: String {
        guard recoveryIntent == nil else { return L("离线") }
        switch target {
        case .local, .namedEnvironment: return L("本机")
        case .ssh(let profile), .container(let profile): return profile.address
        }
    }
    var closedMessage: String {
        isLocalShell ? L("本机 Shell 已结束。重新打开将启动新进程。") : L("SSH 连接已结束，仍可查看输出。")
    }
    var reopenLabel: String {
        if isLocalShell, error != nil, let id = localEnvironmentID, id != "local" { return L("重试此环境") }
        return isLocalShell ? L("打开新 Shell") : L("重新连接")
    }
    func matches(_ host: Host) -> Bool {
        guard case .ssh(let profile) = target else { return false }
        return recoveryIntent == nil && !host.changesConnection(from: profile)
    }

    func localTroubleshootingHost(in workspace: Workspace) -> Host? {
        guard workspace.remoteServiceName == nil, workspace.isPresentedService,
              workspace.available, workspace.hostsLoaded, workspace.tabs.containing(self) != nil,
              let route = workspace.sharedHostRoute(host), matches(route.host),
              recoveryRouteDigest == FileDraftRecord.routeSHA256(route) else { return nil }
        return route.host
    }
    let view: TerminalInputView
    let files: TerminalFiles
    private(set) var commandBlocks: [TerminalCommandBlockInfo] = []
    private(set) var commandFolds: [UUID: TerminalCommandFoldState] = [:]
    private(set) var commandHistory: [TerminalHistoryEntry] = []
    private(set) var commandInputReady = false
    private(set) var commandPanel: TerminalCommandPanelMode?
    private(set) var commandPanelID = UUID()
    private(set) var selectedCommandBlock: UUID?

    func updateCommands() {
        let blocks = view.terminal.commands.summaries
        let history = view.terminal.commands.history
        if commandBlocks != blocks { commandBlocks = blocks }
        if commandHistory != history { commandHistory = history }
        if commandPanel == .blocks { updateCommandFolds() }
        let ready = isAttached && view.terminal.canSearchCommandHistory && !view.terminal.mouseTracking
        if commandInputReady != ready { commandInputReady = ready }
    }

    private func updateCommandFolds() {
        let folds = view.terminal.commandFoldStates
        if commandFolds != folds { commandFolds = folds }
    }

    func openCommandPanel(_ mode: TerminalCommandPanelMode, block: UUID? = nil) {
        commandPanelID = UUID()
        selectedCommandBlock = block
        if mode == .blocks { updateCommandFolds() }
        commandPanel = mode
    }

    func dismissCommandPanel() {
        commandPanel = nil
        selectedCommandBlock = nil
        view.highlightCommandBlock(nil)
    }

    func insertHistory(_ entry: TerminalHistoryEntry, pageDisplayed: Bool) -> SnippetInsertionOutcome {
        guard isAttached, visible, commandInputReady, view.terminal.canSearchCommandHistory, !view.terminal.mouseTracking else {
            return .notConnected
        }
        guard let insertion = SnippetInsertion.prepare(entry.text) else { return .emptySnippet }
        return insertSnippet(insertion, pageDisplayed: pageDisplayed)
    }
    struct ClipboardRequest: Identifiable {
        let id = UUID()
        let byteCount: Int
        fileprivate let text: String

        init(_ text: String) {
            self.text = text
            byteCount = text.utf8.count
        }
    }
    private(set) var clipboardRequest: ClipboardRequest?
    @ObservationIgnored var allowsClipboardOffers = true {
        didSet { if !allowsClipboardOffers { discardClipboardRequest() } }
    }
    @ObservationIgnored private var copyingClipboardRequest: UUID?
    @ObservationIgnored private let clipboardWindowReady: (TerminalInputView, Bool) -> Bool

    private var canConfirmClipboard: Bool {
        allowsClipboardOffers && isAttached && visible && clipboardWindowReady(view, false)
    }

    func receiveOutput(_ data: Data) {
        if let path = directoryParser.consume(data) { cwd = path }
        if isLocalShell, isAttached, directoryReport != directoryParser.report {
            directoryReport = directoryParser.report
        }
        let canOffer = allowsClipboardOffers && isAttached && visible && clipboardWindowReady(view, true)
            && view.copyCenter != nil && clipboardRequest == nil && copyingClipboardRequest == nil
        if canOffer {
            view.feed(data) { [self] text in
                if clipboardRequest == nil { clipboardRequest = ClipboardRequest(text) }
            }
            if clipboardRequest != nil { view.terminal.discardClipboardOSC() }
        } else {
            view.feed(data)
        }
        if !visible && !hasNewOutput && !data.isEmpty { hasNewOutput = true }
    }

    func denyClipboardRequest(_ id: UUID) {
        guard clipboardRequest?.id == id else { return }
        clipboardRequest = nil
    }

    func confirmClipboardRequest(_ id: UUID) async {
        guard let request = clipboardRequest, request.id == id else { return }
        clipboardRequest = nil
        guard canConfirmClipboard, let center = view.copyCenter else { return }
        copyingClipboardRequest = id
        defer {
            if copyingClipboardRequest == id { copyingClipboardRequest = nil }
        }
        let result = await center.copy(text: request.text, sourceId: id, allowsEmpty: true) { [weak self] redacted in
            guard let self, canConfirmClipboard, copyingClipboardRequest == id else { return false }
            return center.writeClipboard(redacted)
        }
        switch result {
        case let .copied(original, redacted):
            view.copyReport?(L("已复制脱敏后的文本到剪贴板（原文 \(original) 字节 → 脱敏后 \(redacted) 字节）。"), false)
        case let .failed(message):
            view.copyReport?(message, true)
        case .superseded:
            break
        }
    }

    private func discardClipboardRequest() {
        view.terminal.discardClipboardOSC()
        clipboardRequest = nil
        if let id = copyingClipboardRequest {
            view.copyCenter?.cancel(sourceId: id)
            copyingClipboardRequest = nil
        }
    }

    private(set) var cwd: String?
    private var directoryReport: TerminalDirectoryParser.Report?
    var localDirectoryHint: URL? {
        guard isLocalShell, isAttached, terminalId != nil else { return nil }
        return directoryReport?.localDirectory
    }
    /// The working directory as the pane header shows it. Only an OSC 7 report
    /// supplies it — nothing is probed, and no path is invented.
    ///
    /// The `~` abbreviation the design asks for needs the remote home
    /// directory, which the daemon's `connected` message does not carry
    /// (`host`, `address`, `username`, fingerprints, `terminal_id`,
    /// `recording_id` only). Rather than guess a home from the username, the
    /// header shows the absolute path the shell reported; the gap is recorded
    /// in the hand-off note.
    var displayCwd: String? {
        Self.displayCwd(path: cwd)
    }

    /// The header's rule, as a pure function so it can be pinned without a
    /// socket: only an absolute path a shell actually reported is shown.
    static func displayCwd(path: String?) -> String? {
        guard let path, path.hasPrefix("/") else { return nil }
        return path
    }
    var canUseFiles: Bool { usesSSH && phase == .attached && files.connected }
    func fileAvailability(serviceAvailable: Bool, declaresFiles: Bool, allowsFiles: Bool) -> FileAvailability {
        if isLocalShell { return .localShell }
        if !usesSSH { return .unsupported }
        if isOpening { return .attaching }
        guard isAttached else { return .disconnected }
        guard serviceAvailable else { return .serviceUnavailable }
        guard allowsFiles else { return declaresFiles ? .restricted : .unsupported }
        return canUseFiles ? .available : .attachmentUnavailable
    }

    @ObservationIgnored private var directoryParser = TerminalDirectoryParser()
    private(set) var terminalId: String?
    private(set) var recordingId: String?
    private(set) var credentialNotice: String?
    private(set) var credentialMissing = false
    @ObservationIgnored private var credentialAdapter: TerminalCredentialAdapter?
    private var credentialConnection: (local: Bool, supported: Bool, login: String?)?

    func attachCredentialAdapter(_ adapter: TerminalCredentialAdapter?) {
        view.credentialActions.invalidate()
        view.credentialActions.cancelMissing()
        credentialAdapter = adapter
        view.credentialActions.sendManual = adapter?.sendManual
        view.credentialActions.cancelManual = adapter?.cancelManual
        credentialNotice = nil
    }

    private func credentialAvailability() -> TerminalCredentialAvailability {
        guard case .ssh(let profile) = target else { return .unsupportedTarget }
        guard isAttached, let terminalId, let terminal = UUID(uuidString: terminalId) else { return .disconnected }
        guard credentialConnection?.local == true else { return .unsupportedTarget }
        guard visible, commandPanel == nil else { return .blocked }
        guard recordingId == nil else { return .recording }
        guard pending.isEmpty, sendTask == nil else { return .inputBusy }
        guard credentialConnection?.supported == true, let credentialAdapter else { return .unsupportedService }
        let live = credentialAdapter.current()
        if case .ready(let binding) = live {
            guard binding.terminal == terminal, binding.pane == id, binding.host == profile.name,
                  binding.login == credentialConnection?.login,
                  !binding.login.isEmpty, !binding.credentialRevision.isEmpty else { return .blocked }
        }
        return live
    }
    private(set) var fingerprintSha256: String?
    var status: String {
        switch phase {
        case .opening: L("正在打开终端…")
        case .attached: isLocalShell ? L("已连接") : L("SSH 已连接")
        case .draining: shutdownMessage ?? L("daemon 正在关闭…")
        case .closed: recoveryIntent == nil ? L("终端已关闭") : L("已恢复离线布局")
        }
    }
    private var shutdownMessage: String?
    private(set) var hasNewOutput = false
    @ObservationIgnored var visible = true {
        didSet {
            if visible { hasNewOutput = false }
            else {
                view.credentialActions.invalidate()
                view.credentialActions.cancelMissing()
                credentialNotice = nil
                dismissCommandPanel()
                discardClipboardRequest()
            }
            if !visible, let window = view.window, window.firstResponder === view {
                window.makeFirstResponder(nil)
            }
        }
    }
    private var issue: Issue?
    var error: String? {
        switch issue {
        case .localized(let value): L(value)
        case .raw(let message): message
        case nil: nil
        }
    }
    private(set) var connectionFailure: SSHConnectionFailure?
    private var phase = Phase.opening
    var isOpening: Bool { phase == .opening }
    var isClosed: Bool { phase == .closed }
    /// Whether this pane's SSH channel is up and taking input.
    ///
    /// Exposed rather than left private because a *frozen* delivery target has to
    /// judge its own connection state without asking "which pane is active now".
    var isAttached: Bool { phase == .attached }

    @ObservationIgnored private var network: URLSession?
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var sshRequestTraceID: String?
    private var usesSSH: Bool { sshHost != nil }
    @ObservationIgnored private var onSSHOpenResult: ((RecentSSHFailures.Outcome) -> Void)?
    @ObservationIgnored private var receiveTask: Task<Void, Never>?
    @ObservationIgnored private var sendTask: Task<Void, Never>?
    @ObservationIgnored private var recoveryProbe: (id: UUID, timeout: Task<Void, Never>)?
    @ObservationIgnored private var pending = [URLSessionWebSocketTask.Message]()
    @ObservationIgnored private var pendingBytes = 0
    @ObservationIgnored private var nextSize: String?
    @ObservationIgnored private var lastSize: String?

    private static let clipboardReady: (TerminalInputView, Bool) -> Bool = { view, receiving in
        NSApp.isActive && (receiving ? view.isFocused : view.window?.isKeyWindow == true)
    }

    convenience init(profile: Host, number: Int, files: TerminalFiles? = nil,
         clipboardWindowReady: @escaping (TerminalInputView, Bool) -> Bool = TerminalSession.clipboardReady) {
        self.init(target: .ssh(profile), number: number, files: files, clipboardWindowReady: clipboardWindowReady)
    }

    init(target: Target, number: Int, files: TerminalFiles? = nil,
         clipboardWindowReady: @escaping (TerminalInputView, Bool) -> Bool = TerminalSession.clipboardReady) {
        self.clipboardWindowReady = clipboardWindowReady
        self.files = files ?? TerminalFiles()
        self.target = target
        self.number = number
        view = TerminalInputView(frame: CGRect(x: 0, y: 0, width: 650, height: 420))
        view.setAccessibilityLabel(accessibilityTitle)
        view.clipboardWindowLost = { [weak self] in self?.discardClipboardRequest() }
        view.credentialActions.current = { [weak self] in self?.credentialAvailability() ?? .disconnected }
        view.credentialActions.allowsGesture = { [weak self] in
            guard let view = self?.view else { return false }
            return view.window?.isKeyWindow == true && view.window?.attachedSheet == nil &&
                !view.isHiddenOrHasHiddenAncestor && !view.isComposing && !view.terminal.mouseTracking
        }
        view.credentialActions.send = { [weak self] intent in
            guard let self, credentialAvailability() == .ready(intent.binding), let credentialAdapter else {
                return .stale
            }
            return await credentialAdapter.send(intent)
        }
        view.credentialActions.show = { [weak self] in self?.credentialNotice = $0 }
        view.credentialActions.showMissing = { [weak self] in self?.credentialMissing = $0 }
        view.sendUserInput = { [weak self] data in
            guard let self, visible else { return }
            if enqueue(data) {
                view.terminal.acceptedCommandInput(data)
                updateCommands()
            }
        }
        view.commandJournalChanged = { [weak self] in self?.updateCommands() }
        view.requestCommandPanel = { [weak self] mode, block in
            guard let self, visible || isClosed else { return false }
            openCommandPanel(mode, block: block)
            return true
        }
        view.sendUserPaste = { [weak self] writes in
            guard let self, visible, enqueue(writes) else { return false }
            for bytes in writes { view.terminal.acceptedCommandInput(bytes) }
            updateCommands()
            return true
        }
        view.sendTerminalReply = { [weak self] data in _ = self?.enqueue(data) }
        view.sendUserControl = { [weak self] data in
            guard let self, visible else { return }
            enqueue(data)
        }
        view.resizePTY = { [weak self] cols, rows in self?.sizeChanged(cols: cols, rows: rows) }
        view.pasteRefused = { [weak self] in
            self?.issue = .localized("无法粘贴此文本。多行粘贴需要远端启用括号粘贴模式。")
        }
    }

    convenience init(recovery: TerminalWorkDraft.Pane) {
        self.init(target: recovery.localShell == true ? .localShell(recovery.host) : .ssh(Host(name: recovery.host, host: recovery.host)),
                  number: recovery.number)
        recoveryIntent = RecoveryIntent(route: recovery.route, remoteInstance: recovery.remoteInstance)
        recoveryRouteDigest = recovery.route
        recoveryRemoteInstance = recovery.remoteInstance
        phase = .closed
        issue = .localized("上次的终端进程已结束。重新连接将打开一个新终端。")
    }

    func start(on daemon: Daemon, revision: UUID? = nil, capabilities: Set<String> = [],
               expectedFileRoute: RemoteEditorRoutePayload? = nil, restoredRoute: RemoteEditorRoutePayload? = nil,
               streamRecoveryScope: StreamRecoveryScope? = nil, container: ContainerCaptureTarget? = nil,
               startDirectory: String? = nil, onSSHOpenResult: ((RecentSSHFailures.Outcome) -> Void)? = nil) {
        boundRoute = restoredRoute
        self.onSSHOpenResult = usesSSH ? onSSHOpenResult : nil
        receiveTask = Task { [weak self] in
            guard let self else { return }
            do {
                let request: URLRequest
                if let id = self.localEnvironmentID {
                    guard restoredRoute == nil, expectedFileRoute == nil, container == nil else {
                        throw DaemonError(message: L("本机终端响应与请求不匹配。"))
                    }
                    request = try await daemon.localTerminalRequest(revision: revision, environmentID: id, startDirectory: startDirectory)
                } else {
                    request = try await daemon.terminalRequest(host: self.host, revision: revision, restoredRoute: restoredRoute, container: container)
                }
                guard !Task.isCancelled else { return }
                self.sshRequestTraceID = request.value(forHTTPHeaderField: "X-Agent2SSH-Trace-Id")
                let network = Daemon.session(requestTimeout: 30)
                let socket = network.webSocketTask(with: request)
                self.network = network
                self.socket = socket
                socket.resume()
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    guard !Task.isCancelled, self.phase != .closed else { return }
                    switch message {
                    case let .data(data):
                        self.receiveOutput(data)
                    case let .string(json):
                        self.handleControl(json, daemon: daemon, revision: revision, capabilities: capabilities,
                                           expectedFileRoute: expectedFileRoute, streamRecoveryScope: streamRecoveryScope)
                    @unknown default:
                        break
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                let response = self.socket?.response as? HTTPURLResponse
                let handshake = response.flatMap { (400...599).contains($0.statusCode) ? $0.statusCode : nil }
                if let handshake {
                    let reason = HTTPURLResponse.localizedString(forStatusCode: handshake)
                    if self.isLocalShell, handshake == 400 {
                        self.issue = .localized("无法启动 \(host)，请检查环境定义和启动目录。")
                    } else {
                        self.issue = .localized("终端握手失败（HTTP \(handshake) · \(reason)）。")
                    }
                } else if self.phase != .draining,
                          self.socket?.closeCode == .invalid || self.socket == nil {
                    if self.issue == nil {
                        self.issue = self.phase == .opening
                            ? .localized("终端握手失败。\(error.localizedDescription)") : .raw(error.localizedDescription)
                    }
                }
                if self.usesSSH, self.phase == .opening, self.connectionFailure == nil, self.issue != nil {
                    let raw = handshake.map { "HTTP \($0) · \(HTTPURLResponse.localizedString(forStatusCode: $0))" }
                        ?? (error as? DaemonError)?.message ?? error.localizedDescription
                    self.connectionFailure = SSHConnectionFailure(
                        raw: raw,
                        traceID: response?.value(forHTTPHeaderField: "X-Agent2SSH-Trace-Id")
                            ?? (error as? DaemonError)?.traceId ?? self.sshRequestTraceID,
                        serviceUnavailable: true)
                }
                self.close()
            }
        }
    }

    func handleControl(_ json: String, daemon: Daemon, revision: UUID?,
                       capabilities: Set<String>, expectedFileRoute: RemoteEditorRoutePayload? = nil,
                       streamRecoveryScope: StreamRecoveryScope? = nil) {
        struct Control: Decodable {
            let type: String
            let error: String?
            let message: String?
            let terminalId: String?
            let recordingId: String?
            let fingerprintSha256: String?
            let targetKind: String?
            let host: String?
            let username: String?
            let shell: String?
            let startDirectory: String?
        }
        guard phase != .closed, let control = try? Daemon.decode(Control.self, from: Data(json.utf8)) else { return }
        switch control.type {
        case "connected":
            guard isOpening else { return }
            if !isLocalShell, control.targetKind == "local" {
                issue = .localized("本机终端响应与请求不匹配。")
                close()
                return
            }
            if isLocalShell {
                guard control.targetKind == "local", control.host == host, daemon.remoteWorkflow == nil,
                      control.fingerprintSha256?.isEmpty != false,
                      let name = control.shell, FilePath.validName(name),
                      name.rangeOfCharacter(from: .controlCharacters) == nil,
                      control.terminalId.flatMap(UUID.init(uuidString:)) != nil else {
                    issue = .localized("本机终端响应与请求不匹配。")
                    close()
                    return
                }
                directoryParser = TerminalDirectoryParser()
                if let path = control.startDirectory, path.hasPrefix("/"), !path.utf8.contains(0) {
                    launchDirectory = URL(fileURLWithPath: path, isDirectory: true)
                }
                shell = name
                view.setAccessibilityLabel(accessibilityTitle)
            }
            phase = .attached
            updateCommands()
            terminalId = control.terminalId
            if usesSSH, capabilities.contains("sftp.terminal"), let revision, let id = control.terminalId.flatMap(UUID.init(uuidString:)) {
                // The capabilities travel with the attachment so a preview or a
                // resume is always gated by the instance that will answer it.
                files.bind(TerminalFileAPI(daemon: daemon, revision: revision, terminal: id,
                                           capabilities: capabilities,
                                           remoteHost: daemon.remoteWorkflow == nil ? nil : host,
                                           expectedRoute: expectedFileRoute, recoveryScope: streamRecoveryScope),
                           hostKey: control.fingerprintSha256)
            }
            recordingId = control.recordingId
            credentialConnection = (daemon.remoteWorkflow == nil,
                                    capabilities.contains("terminal.credential_use.v1"), control.username)
            fingerprintSha256 = control.fingerprintSha256
            let terminal = view.terminalDimensions
            sizeChanged(cols: terminal.cols, rows: terminal.rows)
            if usesSSH { reportSSHOpenResult(.connected) }
        case "error":
            issue = control.error.map(Issue.raw) ?? .localized("终端错误")
            if isLocalShell, isOpening {
                if control.error == "Local terminal initialization failed or shell exited" {
                    issue = .localized("\(host) 初始化失败或 Shell 已退出，请检查启动命令。")
                }
                close()
                return
            }
            if usesSSH, phase == .opening {
                connectionFailure = SSHConnectionFailure(raw: control.error, traceID: sshRequestTraceID)
                let failure = RecentSSHFailures.failure(raw: control.error, traceID: sshRequestTraceID)
                reportSSHOpenResult(failure.map(RecentSSHFailures.Outcome.failed) ?? .ignored)
            }
        case "shutdown":
            attachCredentialAdapter(nil)
            phase = .draining
            discardClipboardRequest()
            updateCommands()
            files.disconnect()
            shutdownMessage = control.message == "server shutting down" ? nil : control.message
            pending.removeAll()
            pendingBytes = 0
            nextSize = nil
        default:
            break
        }
    }

    func focus() {
        guard visible else { return }
        view.window?.makeFirstResponder(view)
    }

    func insertLocalPath(_ path: String, changeDirectory: Bool = false) {
        guard visible, isAttached, isLocalShell,
              let text = FilePath.localInsertion(path, shell: shell, changeDirectory: changeDirectory) else { return }
        focus()
        view.pasteText(text)
    }

    func insertRemotePath(_ path: String) {
        guard visible, canUseFiles, let quoted = FilePath.shellQuoted(path) else { return }
        focus()
        view.pasteText(quoted)
    }

    /// Delivers snippet text to this pane without submitting it.
    ///
    /// The target is re-checked here rather than trusted from the menu that
    /// invoked it: a pane can lose visibility, focus or its connection between
    /// the menu opening and the click, and text must never land in a pane the
    /// user is not looking at. Returns the real outcome, including the
    /// terminal's own refusal — the whole reason this is not a `Void`.
    @discardableResult
    func insertSnippet(_ insertion: SnippetInsertion, pageDisplayed: Bool) -> SnippetInsertionOutcome {
        if let rejection = SnippetTarget.checkDelivery(
            hasTerminal: true, displayed: pageDisplayed,
            connected: phase == .attached && visible,
            holdsFirstResponder: view.holdsFirstResponder,
            appActive: NSApp.isActive) {
            return Self.outcome(rejection)
        }
        if view.isComposing { return .inputComposing }
        // The queue has to be able to take the bytes, or "inserted" would be a
        // claim about text the session is going to drop on the floor.
        let bytes = insertion.text.utf8.count
        guard pendingBytes + bytes <= Self.inputQueueLimit else { return .queueRejected }
        // The text carries no trailing newline (see `SnippetInsertion`), so the
        // shell receives it unsubmitted. Delivery goes through Ghostty's paste
        // path, which applies bracketed-paste mode instead of replaying raw
        // keystrokes — and which *refuses* a multi-line paste when the remote
        // has not enabled that mode. The refusal is reported rather than
        // swallowed: claiming "已插入" for text that never left the client is
        // exactly the failure this guard exists for.
        switch view.deliver(insertion.text) {
        case .accepted: return .inserted
        case .refused: return .refusedByTerminal
        case .queueRejected: return .queueRejected
        case .empty: return .refusedByTerminal
        }
    }

    private(set) var quickPrefill: SnippetInsertion?
    private(set) var quickPrefillOutcome: SnippetInsertionOutcome?

    func prepareQuickPrefill(_ insertion: SnippetInsertion?) {
        quickPrefill = insertion
    }

    func discardQuickPrefill() {
        quickPrefill = nil
        quickPrefillOutcome = nil
    }

    func insertQuickPrefill(pageDisplayed: Bool) {
        guard let quickPrefill else { return }
        if !view.isComposing { focus() }
        let outcome = insertSnippet(quickPrefill, pageDisplayed: pageDisplayed)
        if outcome.isSuccess { discardQuickPrefill() }
        else { quickPrefillOutcome = outcome }
    }

    static let inputQueueLimit = 1_048_576

    private static func outcome(_ rejection: SnippetTarget.Rejection) -> SnippetInsertionOutcome {
        switch rejection {
        case .noTerminal: .noTerminal
        case .pageHidden: .pageHidden
        case .notConnected: .notConnected
        case .notFocused: .notFocused
        case .targetChanged: .targetChanged
        case .inputComposing: .inputComposing
        case .refusedByTerminal: .refusedByTerminal
        }
    }

    /// The pong verifies only the daemon WebSocket. SSH still reports its own
    /// keepalive/closure through terminal events. No shell input is involved.
    func probeAfterSystemChange() {
        guard isAttached, recoveryProbe == nil, let socket else { return }
        let id = UUID()
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            self?.finishRecoveryProbe(id, failed: true)
        }
        recoveryProbe = (id, timeout)
        socket.sendPing { [weak self] error in
            let failed = error != nil
            Task { @MainActor in self?.finishRecoveryProbe(id, failed: failed) }
        }
    }

    private func finishRecoveryProbe(_ id: UUID, failed: Bool) {
        guard let probe = recoveryProbe, probe.id == id else { return }
        probe.timeout.cancel()
        recoveryProbe = nil
        if failed {
            issue = .localized("系统连接变化后，终端连接未响应。可手动重新连接。")
            close()
        }
    }

    func close() {
        guard phase != .closed else { return }
        visible = false
        attachCredentialAdapter(nil)
        phase = .closed
        reportSSHOpenResult(.ignored)
        view.terminal.commandConnectionClosed()
        updateCommands()
        view.cancelPendingCopy()
        files.disconnect()
        receiveTask?.cancel()
        receiveTask = nil
        sendTask?.cancel()
        sendTask = nil
        recoveryProbe?.timeout.cancel()
        recoveryProbe = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        network?.invalidateAndCancel()
        network = nil
        pending.removeAll()
        pendingBytes = 0
        nextSize = nil
    }

    private func reportSSHOpenResult(_ outcome: RecentSSHFailures.Outcome) {
        let callback = onSSHOpenResult
        onSSHOpenResult = nil
        callback?(outcome)
    }

    @discardableResult
    private func enqueue(_ data: Data) -> Bool {
        enqueue([data])
    }

    /// Admit the complete encoded paste or none of its chunks. A rejected
    /// end delimiter must never leave the shell in bracketed-paste mode.
    @discardableResult
    private func enqueue(_ chunks: [Data]) -> Bool {
        let bytes = chunks.reduce(0) { $0 + $1.count }
        guard phase == .attached, bytes > 0 else { return false }
        guard pendingBytes + bytes <= Self.inputQueueLimit else {
            issue = .localized("终端输入队列已满。请先核对远端输入行。")
            return false
        }
        pending.append(contentsOf: chunks.filter { !$0.isEmpty }.map { .data($0) })
        pendingBytes += bytes
        flush()
        return true
    }

    private func sizeChanged(cols newCols: Int, rows newRows: Int) {
        guard let cols = UInt16(exactly: newCols), let rows = UInt16(exactly: newRows),
              cols > 0, rows > 0 else { return }
        nextSize = "{\"type\":\"resize\",\"cols\":\(cols),\"rows\":\(rows)}"
        flush()
    }

    private func flush() {
        guard phase == .attached, sendTask == nil, let socket else { return }
        sendTask = Task { [weak self] in
            guard let self else { return }
            defer { self.sendTask = nil }
            do {
                while self.phase == .attached, !Task.isCancelled {
                    if let size = self.nextSize {
                        self.nextSize = nil
                        if self.lastSize != size {
                            try await socket.send(.string(size))
                            self.lastSize = size
                        }
                    }
                    guard self.phase == .attached, !self.pending.isEmpty else {
                        if self.nextSize != nil { continue }
                        break
                    }
                    let message = self.pending.removeFirst()
                    if case .data(let data) = message { self.pendingBytes -= data.count }
                    try await socket.send(message)
                }
            } catch {
                guard !Task.isCancelled, self.phase == .attached else { return }
                self.issue = .localized("本次输入是否送达待确认。\(error.localizedDescription)")
                self.close()
            }
        }
    }

}

struct TerminalPane: View {
    let terminal: TerminalSession

    var body: some View {
        TerminalCanvas(view: terminal.view, accessibilityTitle: terminal.accessibilityTitle)
    }
}

private struct TerminalCanvas: NSViewRepresentable {
    let view: TerminalInputView
    let accessibilityTitle: String

    func makeNSView(context: Context) -> TerminalInputView {
        view
    }

    func updateNSView(_ nsView: TerminalInputView, context: Context) {
        nsView.setAccessibilityLabel(accessibilityTitle)
    }
}
