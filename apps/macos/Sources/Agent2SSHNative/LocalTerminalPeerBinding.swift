import Foundation
import Observation

/// Captured while the chooser is drawn. Neither rediscovery nor a later menu
/// action can silently substitute another pane (even one with the same alias).
@MainActor
struct LocalTerminalPeerTarget: Identifiable {
    struct Loan {
        let pane: UUID
        let terminal: UUID
        let number: Int
        let fingerprint: String
    }

    let source: UUID
    let sourceTerminal: UUID
    let revision: UUID
    let instance: String?
    let host: IndependentFileHostTarget
    let loan: Loan?

    nonisolated let id: String
    var name: String { host.alias }
    var label: String {
        if let loan { return "SSH · \(name) #\(loan.number)" }
        return L("独立文件连接") + " · " + name
    }

    static func choices(_ session: TerminalSession, in workspace: Workspace) -> [Self] {
        guard session.isLocalShell, session.isAttached, workspace.tabs.containing(session) != nil,
              let localID = session.terminalId.flatMap(UUID.init(uuidString:)),
              workspace.remoteServiceName == nil, workspace.available, workspace.isPresentedService,
              let revision = workspace.hostRevision, workspace.supportsTerminalFiles,
              workspace.supportsShared("sftp.terminal.directory_copy") else { return [] }
        func make(_ profile: Host, loan: Loan?) -> Self {
            Self(source: session.id, sourceTerminal: localID, revision: revision,
                 instance: workspace.directoryQueueInstance,
                 host: IndependentFileHostTarget(workspace: workspace, alias: profile.name, matching: profile),
                 loan: loan, id: loan.map { "pane-\($0.number)-\(profile.name)" } ?? "host-\(profile.name)")
        }
        var items: [Self] = workspace.tabs.sessions.compactMap { pane in
            guard let name = pane.sshHost, let route = workspace.sharedHostRoute(name),
                  let terminal = pane.files.sessionID, let key = pane.fingerprintSha256, !key.isEmpty
            else { return nil }
            let item = make(route.host, loan: Loan(pane: pane.id, terminal: terminal,
                                                   number: pane.number, fingerprint: key))
            return item.matches(pane, route: route) ? item : nil
        }
        if workspace.supportsShared("sftp.browser.attach") {
            items += workspace.hosts.compactMap { profile in
                let item = make(profile, loan: nil)
                return item.host.resolve(in: workspace) == nil ? nil : item
            }
        }
        return items
    }

    func lender(in workspace: Workspace) -> TerminalSession? {
        guard let loan else { return nil }
        return workspace.tabs.sessions.first { $0.id == loan.pane }
    }

    private func matches(_ pane: TerminalSession, route: SharedHostRoute) -> Bool {
        guard let loan else { return false }
        return pane.id == loan.pane && pane.sshHost == name && pane.matches(route.host) &&
            pane.canUseFiles && pane.files.canMergeDirectories && pane.files.revision == revision &&
            pane.files.sessionID == loan.terminal && pane.fingerprintSha256 == loan.fingerprint &&
            pane.terminalId.flatMap(UUID.init(uuidString:)) == loan.terminal &&
            pane.recoveryRouteDigest == FileDraftRecord.routeSHA256(route)
    }

    func resolve(_ session: TerminalSession, in workspace: Workspace) -> SharedHostRoute? {
        guard session.id == source, session.isLocalShell, session.isAttached,
              session.terminalId.flatMap(UUID.init(uuidString:)) == sourceTerminal,
              workspace.tabs.containing(session) != nil, workspace.isPresentedService,
              workspace.remoteServiceName == nil, workspace.directoryQueueInstance == instance,
              workspace.supportsTerminalFiles, workspace.hostRevision == revision,
              workspace.supportsShared("sftp.terminal.directory_copy"),
              let route = host.resolve(in: workspace) else { return nil }
        if loan != nil {
            guard let pane = lender(in: workspace), matches(pane, route: route) else { return nil }
        } else if !workspace.supportsShared("sftp.browser.attach") { return nil }
        return route
    }
}

@MainActor
struct LocalTerminalPeerIntent {
    private struct Listing: Equatable {
        struct Entry: Equatable {
            let name: Data
            let kind: FileEntry.Kind
            let version: FileVersionHint
        }

        let path: Data
        let selected: [Entry]
        let filter: Data
        let hidden: Bool
        let sort: FileSort

        @MainActor init?(_ browser: FileBrowser) {
            guard browser.settled, browser.error == nil, let directory = browser.loadedAbsolutePath else { return nil }
            path = Data(directory.utf8)
            selected = browser.selected.map { Entry(name: $0.id, kind: $0.kind, version: FileVersionHint($0)) }
            filter = Data(browser.filter.utf8)
            hidden = browser.showHidden
            sort = browser.sort
        }
    }

    private let local: Listing
    private let remote: Listing
    let plan: FileTransferPlan

    init?(_ side: FileSide, local: FileBrowser, remote: FileBrowser) {
        guard let left = Listing(local), let right = Listing(remote) else { return nil }
        self.local = left
        self.remote = right
        let from = side == .local ? local : remote
        let to = side == .local ? remote : local
        let rows = from.selected
        guard !rows.isEmpty, rows.allSatisfy({ $0.transferable && FilePath.validName($0.name) }) else { return nil }
        plan = FileTransferPlan(direction: side, source: from.path, destination: to.path,
                                entries: rows, replacing: [])
    }

    func matches(local: FileBrowser, remote: FileBrowser) -> Bool {
        Listing(local) == self.local && Listing(remote) == self.remote
    }
}

/// Owned by the local pane, never by the SwiftUI drawer. The queue has its own
/// browsers and local recovery state. Only BrowserFileLink owns an SSH socket.
@MainActor @Observable
final class LocalTerminalPeerBinding {
    let target: LocalTerminalPeerTarget
    let files = TerminalFiles()
    private(set) var opening = false
    private(set) var checking = false
    private(set) var issue: String?
    private(set) var intent: LocalTerminalPeerIntent?
    private(set) var closed = false
    private(set) var parked: [TerminalFiles.ParkedDirectory] = []
    private var parkedIntents: [UUID: LocalTerminalPeerIntent] = [:]

    @discardableResult
    func park() -> Bool {
        guard !transferring, let saved = files.parkDirectory() else { return false }
        parked.append(saved)
        parkedIntents[saved.task.id] = intent
        intent = nil
        issue = nil
        return true
    }

    func restore(_ id: UUID) {
        guard current, !transferring, !busy, let index = parked.firstIndex(where: { $0.task.id == id }) else { return }
        if (files.directoryRun?.remaining ?? 0) > 0, !park() { return }
        guard files.restoreParked(parked[index]) else { return }
        parked.remove(at: index)
        intent = parkedIntents.removeValue(forKey: id)
        issue = nil
    }
    private var attachment: UUID?
    @ObservationIgnored private weak var source: TerminalSession?
    @ObservationIgnored private weak var workspace: Workspace?
    @ObservationIgnored private var independent: BrowserFileLink?
    @ObservationIgnored private var connection: Task<Void, Never>?
    @ObservationIgnored private var verification: Task<Void, Never>?

    init(_ target: LocalTerminalPeerTarget, session: TerminalSession, workspace: Workspace) {
        self.target = target
        source = session
        self.workspace = workspace
    }

    var transferring: Bool { checking || files.transferring }
    var borrowing: Bool { target.loan != nil && transferring }
    var busy: Bool {
        guard let workspace, let lender = target.lender(in: workspace) else { return false }
        let owner = lender.files
        return (owner.running && !borrowing) || owner.fileConflict != nil ||
            owner.directoryPreview != nil || (owner.directoryRun?.remaining ?? 0) > 0
    }

    private var route: SharedHostRoute? {
        guard !closed, let source, source.files.localPeer === self,
              let workspace, workspace.matchesDirectoryQueueProfile else { return nil }
        return target.resolve(source, in: workspace)
    }

    var current: Bool {
        guard route != nil, let attachment, files.connected, files.sessionID == attachment,
              files.revision == target.revision else { return false }
        return target.loan.map { $0.terminal == attachment } ?? (independent?.isConnected == true)
    }

    static var stale: String { L("文件连接已失效，请重新选择远端。") }

    static func select(_ target: LocalTerminalPeerTarget, session: TerminalSession, workspace: Workspace) {
        guard session.files.localPeer?.transferring != true else { return }
        // A menu can outlive its SSH pane or its service revision. Do not
        // discard a valid attachment while acting on an obsolete selection.
        guard target.resolve(session, in: workspace) != nil else {
            workspace.noteError(Self.stale)
            return
        }
        session.files.localPeer?.close()
        let peer = LocalTerminalPeerBinding(target, session: session, workspace: workspace)
        session.files.localPeer = peer
        peer.open()
    }

    private func open() {
        guard let workspace, let route else { issue = Self.stale; return }
        opening = true
        connection = Task { [weak self] in
            guard let self else { return }
            defer { opening = false; connection = nil }
            do {
                try await workspace.verifySharedHostRoutes([route], revision: target.revision, strict: true)
                guard self.route != nil else { throw DirectoryQueueIssue.stale }
                if let loan = target.loan {
                    // A value scoped to this drawer, using B's exact daemon and
                    // terminal ID. Never borrow B's mutable browser or streams.
                    let (daemon, _) = try workspace.managementService(true, revision: target.revision)
                    let api = TerminalFileAPI(daemon: daemon, revision: target.revision,
                                              terminal: loan.terminal, capabilities: workspace.hostCapabilities)
                    try bind(api, hostKey: loan.fingerprint)
                } else {
                    let link = BrowserFileLink()
                    independent = link
                    link.onDisconnect = { [weak self] in self?.targetClosed() }
                    let api = try await link.open(workspace: workspace, route: route, revision: target.revision)
                    guard let key = link.hostKey else { throw DirectoryQueueIssue.stale }
                    try bind(api, hostKey: key)
                }
            } catch {
                independent?.close()
                if !closed { issue = error.localizedDescription }
            }
        }
    }

    func bind(_ api: any TerminalFileTransport, hostKey: String) throws {
        guard let route, let workspace, attachment == nil, api.revision == target.revision,
              api.terminal != target.sourceTerminal, api.supportsDirectoryCopy,
              target.loan.map({ $0.terminal == api.terminal && $0.fingerprint == hostKey }) ??
                (independent?.isConnected == true) else { throw DirectoryQueueIssue.stale }
        attachment = api.terminal
        files.configureBackground(concurrency: 1, targetIsCurrent: { [weak self] in
            self?.current == true
        }, refresh: { [weak self] in self?.refreshDestination() })
        files.bindDirectoryRecovery(workspace.directoryQueueRecovery, host: target.name,
            routeDigest: FileDraftRecord.routeSHA256(route), instance: target.instance) { [weak self] in
                guard let self, let workspace = self.workspace, self.current else { throw DirectoryQueueIssue.stale }
                try await workspace.verifySharedHostRoutes([route], revision: api.revision, strict: true)
                guard self.current else { throw DirectoryQueueIssue.stale }
                return FileDraftRecord.routeSHA256(route)
            }
        files.bind(api, hostKey: hostKey)
        files.refresh(.remote)
    }

    private func refreshDestination() {
        guard let plan = intent?.plan, let source else { return }
        if plan.direction == .local {
            if files.remote.isSettled(at: plan.destination) { files.refresh(.remote) }
        } else if source.files.local.isSettled(at: plan.destination) {
            source.files.refresh(.local)
        }
    }

    private func reserve() -> Bool {
        guard current, !transferring, !busy, let workspace else { return false }
        target.lender(in: workspace)?.files.borrowingPeer = self
        return true
    }

    private var drag: (id: UUID, intent: LocalTerminalPeerIntent)?

    func dropID(on side: FileSide) -> UUID? {
        drag?.intent.plan.direction == side.other ? drag?.id : nil
    }

    func cancelDrag(_ id: UUID) {
        if drag?.id == id { drag = nil }
    }

    func beginDrag(_ side: FileSide, entry: FileEntry) -> UUID? {
        drag = nil
        guard let source, current, !transferring, !busy else { return nil }
        let browser = side == .local ? source.files.local : files.remote
        if !browser.selection.contains(entry.id) { browser.selection = [entry.id] }
        guard let intent = LocalTerminalPeerIntent(side, local: source.files.local, remote: files.remote) else { return nil }
        let id = UUID()
        drag = (id, intent)
        return id
    }

    func finishDrag(_ side: FileSide, id: UUID) {
        guard let pending = drag, pending.id == id else { return }
        drag = nil
        guard let source, pending.intent.plan.direction == side,
              let workspace, workspace.terminal === source, source.files.showsLocalPeer,
              pending.intent.matches(local: source.files.local, remote: files.remote) else {
            issue = L("文件端点、目录或选区已变化，请重新选择。")
            return
        }
        prepare(side)
    }

    func prepare(_ side: FileSide) {
        guard let source, !source.files.running, files.directoryPreview == nil,
              let next = LocalTerminalPeerIntent(side, local: source.files.local, remote: files.remote),
              reserve() else { issue = L("文件端点、目录或选区已变化，请重新选择。"); return }
        if (files.directoryRun?.remaining ?? 0) > 0 {
            guard park() else { return }
        } else if let task = files.task { files.dismissTask(task.id) }
        issue = nil
        intent = next
        files.previewBrowserTransfer(next.plan, host: target.name)
    }

    func cancelPreview() {
        files.cancelDirectoryPreview()
        intent = nil
    }

    func confirm(_ preview: DirectoryTransferPreview, choices: [Int: DirectoryTransferPreview.Decision]) {
        guard !checking, files.directoryPreview?.id == preview.id else { return }
        verify { [weak self] in
            guard let self, let source = self.source, !source.files.running,
                  self.files.directoryPreview?.id == preview.id,
                  preview.terminal == self.attachment, preview.revision == self.target.revision,
                  let intent = self.intent, preview.plan.direction == intent.plan.direction,
                  intent.matches(local: source.files.local, remote: self.files.remote)
            else { throw IndependentFileAPI.directoryChanged }
            self.files.confirmDirectoryTransfer(choices)
        }
    }

    func resume(_ id: UUID) {
        guard !checking, files.canContinueDirectory, files.task?.id == id else { return }
        verify { [weak self] in
            guard let self, self.files.task?.id == id, self.files.canContinueDirectory else {
                throw DirectoryQueueIssue.stale
            }
            self.files.continueDirectoryTransfer()
        }
    }

    private func verify(_ action: @escaping @MainActor () throws -> Void) {
        guard let route, let workspace, reserve() else {
            cancelPreview()
            issue = busy ? L("远端窗格正在处理文件，请稍后重试。") : Self.stale
            return
        }
        checking = true
        verification = Task { [weak self] in
            guard let self else { return }
            defer { checking = false; verification = nil }
            do {
                try await workspace.verifySharedHostRoutes([route], revision: target.revision, strict: true)
                try Task.checkCancellation()
                guard current else { throw DirectoryQueueIssue.stale }
                try action()
            } catch {
                if files.directoryPreview != nil { cancelPreview() }
                if !closed { issue = error.localizedDescription }
            }
        }
    }

    func cancel() {
        verification?.cancel()
        if files.transferring { files.cancelTransfer() }
        if files.directoryPreview != nil { cancelPreview() }
    }

    func targetClosed() {
        close()
        issue = Self.stale
    }

    func close() {
        guard !closed else { return }
        closed = true
        drag = nil
        connection?.cancel()
        cancel()
        independent?.close()
        independent = nil
        for saved in parked {
            if let id = saved.checkpoint?.id { files.directoryQueueStore?.release(id) }
        }
        parked.removeAll()
        parkedIntents.removeAll()
        files.disconnect()
    }
}
