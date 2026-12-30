import Darwin
import Foundation
import Observation

enum FileSide: String, CaseIterable, Codable, Sendable {
    case local, remote
    var title: String { self == .local ? L("本机") : L("远端") }
    var other: FileSide { self == .local ? .remote : .local }
}

@MainActor @Observable
final class FileBrowser {
    enum Navigation: Equatable { case visit, back, forward, refresh }

    private(set) var path: String
    var draft: String
    var selection = Set<Data>()
    struct Reveal: Equatable {
        let request = UUID()
        let entry: Data
    }
    private(set) var reveal: Reveal?
    var showHidden = false
    var filter = ""
    var sort = FileSort.default {
        didSet { rebuildOrder() }
    }
    private(set) var entries: [FileEntry] = [] {
        didSet { rebuildOrder() }
    }
    /// Entries in their final display order, rebuilt once per listing or sort
    /// change. Filtering and row rendering only scan this array; a large
    /// directory is never re-sorted for every row.
    private(set) var ordered: [FileEntry] = []
    /// Test probe: counts actual sort passes, so a regression that re-sorts on
    /// every `visible` access is caught without a profiling harness.
    @ObservationIgnored var sortComputations = 0
    private(set) var history: [String] = []
    private(set) var forwardHistory: [String] = []
    private(set) var loading = false
    private(set) var error: String?
    /// A structured reason for the current error, so the view can tell a policy
    /// refusal from an I/O failure instead of matching on message text.
    private(set) var failure: DaemonError?
    private(set) var hasListing = false
    private var listingLocationChanged = false
    @ObservationIgnored private var reading: Task<Void, Never>?

    init(path: String) {
        self.path = path
        draft = path
    }

    var visible: [FileEntry] {
        ordered.filter { entry in
            (showHidden || !entry.name.hasPrefix(".")) &&
            (filter.isEmpty || entry.name.localizedStandardContains(filter))
        }
    }

    var hasPathDraft: Bool { !draft.utf8.elementsEqual(path.utf8) }

    var settled: Bool { hasListing && !loading && !listingLocationChanged && !hasPathDraft }

    var loadedAbsolutePath: String? {
        guard hasListing, path.utf8.first == 47 else { return nil }
        return path
    }

    var directoryAncestors: [String] {
        guard let path = loadedAbsolutePath, path != "/" else { return [] }
        // A slash followed by a combining mark can be one Swift Character.
        // Split at the POSIX separator byte and keep the exact path prefixes.
        let bytes = path.utf8
        return ["/"] + bytes.indices.dropFirst().compactMap { index in
            bytes[index] == 47 ? String(decoding: bytes[..<index], as: UTF8.self) : nil
        }
    }

    var selected: [FileEntry] { visible.filter { selection.contains($0.id) } }

    /// The single selected regular file, when exactly one row is selected. Used
    /// by the preview entry points so "preview" always means one known file.
    /// A background transfer may refresh its original directory, but must
    /// not cancel an in-flight navigation or erase an unsubmitted path draft.
    func isSettled(at directory: String) -> Bool {
        settled && path.utf8.elementsEqual(directory.utf8)
    }

    var selectedFile: FileEntry? {
        let chosen = selected
        return chosen.count == 1 && chosen[0].kind == .regular ? chosen[0] : nil
    }

    func load(_ destination: String, back: Bool = false, reveal target: Data? = nil,
              preservingDraftEdits: Bool = false, onFailure: (@MainActor (any Error) -> Void)? = nil,
              using read: @escaping @MainActor (String) async throws -> FileListing) {
        load(destination, navigation: back ? .back : .visit, reveal: target,
             preservingDraftEdits: preservingDraftEdits, onFailure: onFailure, using: read)
    }

    func load(_ destination: String, navigation: Navigation, reveal target: Data? = nil,
              preservingDraftEdits: Bool = true, onFailure: (@MainActor (any Error) -> Void)? = nil,
              using read: @escaping @MainActor (String) async throws -> FileListing) {
        switch navigation {
        case .back:
            guard history.last?.utf8.elementsEqual(destination.utf8) == true else { return }
        case .forward:
            guard forwardHistory.last?.utf8.elementsEqual(destination.utf8) == true else { return }
        case .refresh:
            guard !loading, destination.utf8.elementsEqual(path.utf8) else { return }
        case .visit: break
        }
        reading?.cancel()
        loading = true
        error = nil
        failure = nil
        let replacesDraft = navigation != .refresh || (!hasListing && !hasPathDraft)
        let submittedDraft = Data(draft.utf8)
        reading = Task { [weak self] in
            do {
                let listing = try await read(destination)
                guard let self, !Task.isCancelled else { return }
                let changedDirectory = !listing.path.utf8.elementsEqual(path.utf8)
                if (navigation == .back || navigation == .forward || (navigation == .refresh && hasListing)),
                   !listing.path.utf8.elementsEqual(destination.utf8) {
                    if navigation == .refresh { listingLocationChanged = true }
                    throw DaemonError(message: L("目录位置已变化：\(destination)"))
                }
                if changedDirectory {
                    switch navigation {
                    case .visit:
                        if hasListing { history.append(path) }
                        forwardHistory.removeAll()
                    case .back:
                        history.removeLast()
                        forwardHistory.append(path)
                    case .forward:
                        forwardHistory.removeLast()
                        history.append(path)
                    case .refresh: break // The first listing can canonicalize its seed path.
                    }
                    selection.removeAll()
                } else {
                    selection.formIntersection(listing.entries.map(\.id))
                }
                path = listing.path
                if replacesDraft && (!preservingDraftEdits || Data(draft.utf8) == submittedDraft) {
                    draft = listing.path
                }
                entries = listing.entries
                hasListing = true
                listingLocationChanged = false
                if let target {
                    if let entry = listing.entries.first(where: { $0.id == target }) {
                        filter = ""
                        if entry.name.hasPrefix(".") { showHidden = true }
                        selection = [target]
                        reveal = Reveal(entry: target)
                    } else {
                        error = L("搜索结果已不在原目录。")
                    }
                }
                loading = false
                reading = nil
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.error = error.localizedDescription
                self.failure = error as? DaemonError
                loading = false
                reading = nil
                onFailure?(error)
            }
        }
    }

    func returnToListedDirectory() {
        guard hasListing, hasPathDraft else { return }
        cancelRead()
        draft = path
        if !listingLocationChanged {
            error = nil
            failure = nil
        }
    }

    func cancelRead() {
        reading?.cancel()
        reading = nil
        loading = false
    }

    private func rebuildOrder() {
        sortComputations += 1
        ordered = FileEntrySort.sorted(entries, by: sort)
    }
}

struct FileTransferPlan: Sendable {
    let direction: FileSide
    let source: String
    let destination: String
    let entries: [FileEntry]
    let replacing: Set<Data>
    var destinationVersions: [Data: FileVersionHint] = [:]
    var sourceRoots: [DirectoryTransferRoot]? = nil

    var label: String { direction == .local ? L("上传") : L("下载") }
}

/// One file inside a batch, and the only thing that owns a `transfer_id`.
///
/// The batch has its own identity; a file must never borrow it. Everything a
/// retry needs is frozen here at creation — the daemon instance, the terminal
/// attachment, the direction, both paths and the overwrite decision — so
/// "continue" can never be reconstructed from whatever the panel happens to be
/// browsing when the user clicks.
struct TransferFile: Identifiable, Sendable {
    /// The daemon `transfer_id`. A continue reuses it; a restart replaces it.
    let id: UUID
    let direction: FileSide
    /// Absolute source path on the side the bytes come from.
    let source: String
    /// Absolute destination path on the side they go to.
    let destination: String
    let fileName: String
    /// Whether the daemon declared `sftp.terminal.resume` when this record was
    /// created. Only then may `resume: true` be sent, and only then can the
    /// record ever become resumable.
    let resumeCapable: Bool
    /// The overwrite decision taken at start time, kept so a continue never
    /// silently changes it.
    let replace: Bool
    /// The daemon instance and terminal attachment this copy belongs to.
    let revision: UUID
    let terminal: UUID
    /// The source size the listing reported, when it did. Used to answer
    /// "obviously too large" without any I/O and to describe progress.
    let knownSize: UInt64?
    var sourceVersion: FileVersionHint? = nil
    var destinationVersion: FileVersionHint? = nil
    var conflict: TerminalFileConflict? = nil

    var state: State = .waiting
    /// The offset this attempt continued from, straight from the daemon.
    var resumedFrom: UInt64?
    /// Progress bytes as the daemon reports them: already offset-inclusive.
    var bytes: UInt64?
    var total: UInt64?
    /// The daemon's own wording for a refusal, kept verbatim so a
    /// `resume_rejected:` reason is never flattened into generic text.
    var reason: String?

    enum State: String, Sendable {
        case waiting, transferring, cancelling, cancelled, failed
        /// Interrupted with a partial the daemon will accept a continue for.
        case resumable
        case resuming
        /// The daemon refused the partial; only a new transfer id can proceed.
        case restartRequired
        /// The reply never arrived. Nothing is retried until the user looks.
        case unconfirmed
        case done
    }

    var label: String { direction == .local ? L("上传") : L("下载") }

    /// Whether the user may press "继续传输" right now. Deliberately narrow:
    /// a cancel in flight, an unknown outcome and a refusal all fail it.
    var canContinue: Bool {
        resumeCapable && (state == .resumable || state == .cancelled || state == .failed)
    }

    /// Whether a continue is meaningful at all for this record's kind.
    var canRestart: Bool {
        state == .restartRequired || state == .failed || state == .cancelled || state == .resumable
    }
}

/// The immutable facts about one batch, frozen when it is started. A task
/// stays bound to the pane, connection and paths it began with, so switching
/// panes or tabs never redirects an in-flight copy.
/// Turns a failed attempt into exactly one state. Pure, so every rule is
/// pinned without a daemon — and so there is exactly one place that can decide
/// "this is resumable", rather than several that might disagree.
enum TransferFailure {
    /// `stopping` is true while this pane is cancelling its own work.
    static func classify(_ error: any Error, resumeCapable: Bool, stopping: Bool) -> TransferFile.State {
        guard let daemon = error as? DaemonError else {
            return resumeCapable ? .resumable : .failed
        }
        // The write may have landed. Nothing is retried automatically, and it
        // is not "failed" either — the offset on disk is unknown.
        if daemon.kind == .resultUnknown { return .unconfirmed }
        if daemon.code == "sftp_stream_missing" { return .restartRequired }
        switch daemon.status {
        case 409:
            let lowered = daemon.message.lowercased()
            if lowered.contains("resume_rejected") { return .restartRequired }
            // The attachment is busy with this very transfer. Not a reason to
            // fork a new id; waiting is.
            if lowered.contains("active") || lowered.contains("in progress") { return .resumable }
            // A destination conflict: a new id cannot fix it either, so the
            // user has to decide.
            return .restartRequired
        case 410:
            return .cancelled
        case 400:
            // A rejected request never moved bytes; the partial (if any) is
            // still whatever it was, so a resume-capable record can continue.
            return resumeCapable ? .resumable : .failed
        default:
            break
        }
        if stopping { return .cancelled }
        return resumeCapable ? .resumable : .failed
    }
}

struct TransferTask: Identifiable, Sendable {
    let id: UUID
    let direction: FileSide
    let host: String
    let fileName: String
    let destination: String
    let itemCount: Int
    var files: [TransferFile]

    /// The record currently being copied, if any.
    var activeFileID: UUID?
    /// Set when the batch stopped before every file was attempted.
    var stoppedEarly = false

    /// The batch's own roll-up state, derived from its files so the summary can
    /// never disagree with the rows under it.
    var batchFailure: String? = nil
    var batchCancelled = false
    var batchUnconfirmed = false
    var directoryRemaining: Int? = nil
    var directoryRunning = false
    var directorySkipped = 0
    var skippedAll: Bool { itemCount == 0 && directorySkipped > 0 }

    var state: State {
        if files.contains(where: { $0.state == .transferring || $0.state == .resuming }) { return .running }
        if files.contains(where: { $0.state == .cancelling }) { return .cancelling }
        if directoryRunning { return .running }
        if files.contains(where: { $0.state == .unconfirmed }) || batchUnconfirmed { return .unconfirmed }
        if files.contains(where: { $0.state == .restartRequired }) { return .restartRequired }
        if files.contains(where: { $0.canContinue }) { return .resumable }
        if files.contains(where: { $0.state == .failed }) || batchFailure != nil { return .failed }
        if files.contains(where: { $0.state == .cancelled }) || batchCancelled { return .cancelled }
        if directoryRemaining.map({ $0 > 0 }) == true || files.contains(where: { $0.state == .waiting }) { return .resumable }
        return .finished
    }

    enum State: String, Sendable {
        case running, cancelling, cancelled, failed, resumable, restartRequired, unconfirmed, finished
    }

    var label: String { direction == .local ? L("上传") : L("下载") }
    var sourceEndpoint: String { direction == .local ? L("此 Mac") : host }
    var destinationEndpoint: String { direction == .local ? host : L("此 Mac") }
    var endpointRoute: String { L("\(sourceEndpoint) → \(destinationEndpoint)") }
    var summary: String { L("\(label) · \(fileName) · \(endpointRoute)") }

    var destinationPath: String {
        if directoryRemaining == nil, itemCount == 1, files.count == 1, let file = files.first {
            return file.destination
        }
        return destination
    }

    var localDestinationURL: URL? {
        guard direction == .remote, state == .finished, !skippedAll, destinationPath.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: destinationPath)
    }
    var isRunning: Bool { state == .running || state == .cancelling }
    var completedCount: Int { files.filter { $0.state == .done }.count }
    var resumableCount: Int { files.filter(\.canContinue).count }
    var waitingCount: Int { files.filter { $0.state == .waiting }.count }
    var continuableCount: Int { files.filter { $0.canContinue || $0.state == .waiting }.count }

    /// The file whose progress the strip should show: the active one, else the
    /// last one that ran.
    var progressFile: TransferFile? {
        if let activeFileID, let file = files.first(where: { $0.id == activeFileID }) { return file }
        return files.last { $0.state == .done || $0.state == .failed || $0.state == .cancelled }
    }

    /// Where the batch really stands, in one sentence a person can act on.
    var stateLabel: String {
        switch state {
        case .running:
            let position = min(completedCount + 1, max(1, files.count))
            return files.count == 1 ? L("进行中") : L("进行中 \(position)/\(files.count)")
        case .cancelling: return L("正在取消…")
        case .cancelled: return L("已取消")
        case .failed: return L("已失败")
        case .resumable: return L("可继续 \(directoryRemaining ?? continuableCount) 项")
        case .restartRequired: return L("需重新开始")
        case .unconfirmed: return L("结果待确认")
        case .finished:
            if skippedAll { return L("跳过 \(directorySkipped) 项") }
            if directorySkipped > 0 { return L("已完成 \(itemCount) 项，跳过 \(directorySkipped) 项") }
            return L("已完成")
        }
    }
}

@MainActor @Observable
final class TerminalFiles {
    /// Identity of this file panel instance, frozen for its lifetime. A drag
    /// is only valid between the two columns of the same panel.
    let paneID = UUID()
    let local = FileBrowser(path: ProcessInfo.processInfo.environment["HOME"]
                            ?? FileManager.default.homeDirectoryForCurrentUser.path)
    let remote = FileBrowser(path: ".")
    /// The terminal attachment and daemon revision this panel is bound to.
    /// Both change when the connection is replaced, invalidating old drags.
    private(set) var sessionID: UUID?
    private(set) var revision: UUID?
    private(set) var connected = false
    // A local drawer owns the independent queue. An SSH pane only lends
    // its attachment, and cannot start a competing transfer while on loan.
    var localPeer: LocalTerminalPeerBinding?
    weak var borrowingPeer: LocalTerminalPeerBinding?
    private var ownRunning = false
    private var ownTransferring = false
    private(set) var running: Bool {
        get { ownRunning || borrowingPeer?.borrowing == true }
        set { ownRunning = newValue }
    }
    private(set) var transferring: Bool {
        get { ownTransferring || localPeer?.transferring == true }
        set { ownTransferring = newValue }
    }
    private(set) var stopping = false
    private(set) var progress: FileProgress?
    // An unrelated notice (for example, skipping an identical file) must
    // remain visible even if the previous transfer still owns its queue.
    private(set) var showsFileNotice = false
    private(set) var status: String? {
        didSet { showsFileNotice = false }
    }
    private(set) var failed = false
    /// The transfer this pane is running or last ran. Kept after completion so
    /// the summary can explain what happened, not just disappear.
    private(set) var task: TransferTask?
    /// Whether the bound daemon declared `sftp.terminal.resume`. Never inferred
    /// from a version string: an older daemon ignores the field.
    private(set) var canResume = false
    private(set) var canPreview = false
    private(set) var directoryPreview: DirectoryTransferPreview?
    private(set) var fileConflict: TerminalFileConflict?
    private(set) var directoryRun: DirectoryTransferRun?
    private(set) var directoryQueueStore: DirectoryQueueRecovery?
    private(set) var directoryQueueChecking: Set<UUID> = []
    private(set) var directoryQueueChecked: Set<UUID> = []
    private(set) var directoryQueueErrors: [UUID: String] = [:]
    @ObservationIgnored private var directoryQueueHost: String?
    @ObservationIgnored private var directoryQueueRoute: String?
    @ObservationIgnored private var directoryQueueInstance: String?
    @ObservationIgnored private var verifyDirectoryQueueRoute: (@MainActor () async throws -> String)?
    @ObservationIgnored private var directoryCheckpoint: DirectoryQueueProgress?
    @ObservationIgnored private var detachDirectoryQueue = false
    private(set) var canMergeDirectories = false
    private var hostKey: String?
    var canContinueDirectory: Bool {
        guard let run = directoryRun, run.remaining > 0, let api, connected, !running,
              canMergeDirectories, backgroundTargetIsCurrent?() ?? true else { return false }
        return api.terminal == run.terminal || (run.hostKey != nil && hostKey == run.hostKey)
    }
    // Keep the chooser open across focus changes without selecting a peer.
    var showsLocalPeer = false
    var queueOwner: TerminalFiles { localPeer?.files ?? self }
    let preview = FilePreviewModel()
    struct RecoveryRow: Identifiable {
        let checkpoint: StreamCheckpoint
        var id: UUID { checkpoint.id }
        var checking = false
        var result: StreamRecoveryInspection?
        var error: String?
    }

    var recoveryPresented = false
    private(set) var recoveryRows: [RecoveryRow] = []
    private(set) var recoveryIssue: String?
    private(set) var hasRecovery = false
    private(set) var recoveryLoading = false

    @ObservationIgnored private var api: (any TerminalFileTransport)?
    @ObservationIgnored private var transferIDs = Set<UUID>()
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var fileConflictWork: Task<Void, Never>?
    @ObservationIgnored private var fileAttachment = UUID()
    @ObservationIgnored private var rateWaits: [UUID: Task<Void, any Error>] = [:]
    @ObservationIgnored private var backgroundTargetIsCurrent: (@MainActor () -> Bool)?
    @ObservationIgnored private var backgroundRefresh: (() -> Void)?
    @ObservationIgnored private var rateWaitDeadline: ContinuousClock.Instant?
    private(set) var directoryConcurrency = 1

    func configureBackground(concurrency: Int, targetIsCurrent: @escaping @MainActor () -> Bool,
                             refresh: @escaping () -> Void) {
        directoryConcurrency = max(1, min(3, concurrency))
        backgroundTargetIsCurrent = targetIsCurrent
        backgroundRefresh = refresh
    }

    func bind(_ api: any TerminalFileTransport, hostKey: String? = nil) {
        cancelFileConflict()
        fileAttachment = UUID()
        self.api = api
        self.hostKey = hostKey
        canMergeDirectories = api.supportsDirectoryCopy
        connected = true
        sessionID = api.terminal
        revision = api.revision
        canResume = api.supportsResume
        canPreview = api.supportsPreview
        hasRecovery = (api as? TerminalFileAPI)?.streamRecovery != nil
    }

    func disconnect() {
        localPeer?.close()
        localPeer = nil
        borrowingPeer?.targetClosed()
        borrowingPeer = nil
        connected = false
        cancelFileConflict()
        directoryPreview = nil
        directoryQueueChecked.removeAll()
        if directoryCheckpoint != nil {
            if running { detachDirectoryQueue = true }
            else { releaseDirectoryQueue() }
        }
        recoveryPresented = false
        recoveryRows = []
        recoveryLoading = false
        hasRecovery = false
        sessionID = nil
        api?.invalidate()
        api = nil
        local.cancelRead()
        remote.cancelRead()
        rateWaits.values.forEach { $0.cancel() }
        // The preview rode on this attachment; it cannot outlive it.
        preview.invalidate()
        // The daemon cancels unpublished transfers when the owning socket
        // closes. Keep the response task alive so it can report the outcome.
        if transferring { stopping = true }
    }

    func browser(_ side: FileSide) -> FileBrowser { side == .local ? local : remote }

    func loadLocalInitial(_ directory: URL? = nil) {
        guard !local.hasListing, !local.loading, local.error == nil, !local.hasPathDraft else { return }
        if let directory {
            local.load(directory.path, navigation: .visit) { try await Self.list(.local, $0, nil) }
        } else {
            refresh(.local)
        }
    }

    /// Only an explicit click can consume a terminal hint. Keep the last good
    /// path and any edits until the requested directory actually lists.
    func locateLocalDirectory(_ displayed: URL?, current: URL?) {
        guard let displayed, displayed.isFileURL, displayed.host?.isEmpty != false,
              displayed.path.hasPrefix("/"), !displayed.path.hasPrefix("//"),
              !displayed.path.utf8.contains(0), let current,
              displayed.absoluteString.utf8.elementsEqual(current.absoluteString.utf8) else {
            note(L("终端目录已失效，请核对后重试。"))
            return
        }
        if showsFileNotice { status = nil }
        local.load(displayed.path, navigation: .visit) { path in
            try await Self.list(.local, path, nil)
        }
    }

    func loadInitial() {
        if !local.hasListing { refresh(.local) }
        if !remote.hasListing { refresh(.remote) }
    }

    func navigate(_ side: FileSide, _ path: String, reveal: Data? = nil) {
        // Batch completions and editor saves also call this with the listed path.
        if reveal == nil && browser(side).path.utf8.elementsEqual(path.utf8) {
            refresh(side)
        } else {
            loadDirectory(side, path, navigation: .visit, reveal: reveal)
        }
    }

    func submitPath(_ side: FileSide) {
        loadDirectory(side, browser(side).draft, navigation: .visit)
    }

    func goBack(_ side: FileSide) {
        guard let destination = browser(side).history.last else { return }
        loadDirectory(side, destination, navigation: .back)
    }

    func goForward(_ side: FileSide) {
        guard let destination = browser(side).forwardHistory.last else { return }
        loadDirectory(side, destination, navigation: .forward)
    }

    func refresh(_ side: FileSide) {
        loadDirectory(side, browser(side).path, navigation: .refresh)
    }

    private func loadDirectory(_ side: FileSide, _ path: String, navigation: FileBrowser.Navigation,
                               reveal: Data? = nil) {
        guard side == .local || connected else { return }
        let browser = browser(side)
        if navigation != .refresh { browser.draft = path }
        let api = self.api
        browser.load(path, navigation: navigation, reveal: reveal) { path in
            guard !path.isEmpty, !path.utf8.contains(0) else {
                throw DaemonError(message: L("请输入有效的目录路径"), code: "invalid_directory_path")
            }
            return try await Self.list(side, path, api)
        }
    }

    func change(_ side: FileSide, _ request: FileRequest, label: String) {
        let api = self.api
        start { [weak self] in
            try await Self.apply(side, request, api)
            self?.status = label
        }
    }

    func remove(_ side: FileSide, paths: [String], directories: Set<String>, recursive: Bool) {
        let api = self.api
        start { [weak self] in
            var count = 0
            do {
                for path in paths {
                    guard side == .local || self?.connected == true else { throw Self.disconnected }
                    let directory = directories.contains(path)
                    try await Self.apply(side, FileRequest(operation: .remove, path: path, directory: directory,
                                                         recursive: directory && recursive), api)
                    count += 1
                }
                self?.status = L("已删除 \(count) 项")
            } catch {
                throw DaemonError(message: L("已删除 \(count)/\(paths.count) 项。\(error.localizedDescription)"))
            }
        }
    }

    func plan(_ side: FileSide, entries: [FileEntry]? = nil, source: String? = nil,
              managedPreview: Bool = false) throws -> FileTransferPlan {
        let selected = entries ?? browser(side).selected
        let target = browser(side.other)
        guard connected, browser(side).settled, target.settled, !selected.isEmpty else {
            throw DaemonError(message: L("请先打开目标目录并选择源文件。"))
        }
        guard selected.allSatisfy(\.transferable) else {
            throw DaemonError(message: L("请选择普通文件或目录。符号链接与特殊文件不参与传输。"))
        }
        var replacing = Set<Data>()
        var destinationVersions: [Data: FileVersionHint] = [:]
        for entry in selected where !managedPreview {
            guard let existing = target.entries.first(where: { $0.id == entry.id }) else { continue }
            guard existing.kind == .regular, entry.kind == .regular else {
                if canMergeDirectories && selected.contains(where: \.isDirectory) { continue }
                throw DaemonError(message: L("目标已有同名项目「\(entry.name)」。请先另选目录或更名。"))
            }
            replacing.insert(entry.id)
            destinationVersions[entry.id] = FileVersionHint(existing)
        }
        return FileTransferPlan(direction: side, source: source ?? browser(side).path,
                                destination: target.path, entries: selected, replacing: replacing,
                                destinationVersions: destinationVersions)
    }

    /// Freezes the pane, session, connection, settled directory and the exact
    /// dragged file identities into an in-app drag. Returns nil when no live
    /// attachment exists, so an unbound pane can never originate a transfer.
    func dragPayload(_ side: FileSide, entries: [FileEntry], host: String) -> FileDragPayload? {
        guard connected, let sessionID, let revision, !entries.isEmpty else { return nil }
        return FileDragPayload(paneID: paneID, sessionID: sessionID, revision: revision,
                               side: side, directory: browser(side).path,
                               destination: browser(side.other).path, names: entries.map(\.name), host: host)
    }

    /// Validates a dropped payload against the *current* pane state and then
    /// uses the existing `plan` route, so overwrite confirmation, conflict
    /// handling, resumable transfers and the serial queue are shared verbatim.
    func planDrop(_ payload: FileDragPayload, targetSide: FileSide, managedPreview: Bool = false) throws -> FileTransferPlan {
        let source = payload.side
        let gate = FileDropEvaluator.Context(
            payload: payload,
            targetPaneID: paneID,
            targetSessionID: sessionID ?? UUID(),
            targetRevision: revision ?? UUID(),
            targetSide: targetSide,
            currentTargetDirectory: browser(targetSide).path,
            sourceDirectory: browser(source).path,
            sourceEntries: browser(source).entries,
            sourceSettled: browser(source).settled,
            targetSettled: browser(targetSide).settled,
            connected: connected,
            running: running)
        switch FileDropEvaluator.evaluate(gate) {
        case .rejected(let message):
            throw DaemonError(message: message)
        case .accepted(let side, let entries):
            return try plan(side, entries: entries, managedPreview: managedPreview)
        }
    }

    /// A plain status line with no work behind it, for a refused gesture such
    /// as "that row cannot be previewed".
    func note(_ message: String) {
        status = message
        showsFileNotice = true
        failed = false
    }

    func report(_ error: any Error) {
        status = error.localizedDescription
        showsFileNotice = !transferring
        // The file's own state was already decided where the failure happened;
        // only an attempt that never reached that point is classified here.
        if transferring {
            markActiveStopped(error: error)
            // Failures before any file copy (e.g. directoryPlan / mkdir) leave
            // no file in a failed state; record the batch-level outcome so the
            // summary never collapses to `.finished`.
            if var current = task {
                let hasFileFailure = current.files.contains {
                    switch $0.state {
                    case .failed, .restartRequired, .unconfirmed, .resumable, .cancelled:
                        return true
                    default:
                        return false
                    }
                }
                if !hasFileFailure {
                    if (error as? DaemonError)?.kind == .resultUnknown {
                        current.batchUnconfirmed = true
                    } else if stopping {
                        current.batchCancelled = true
                    } else {
                        current.batchFailure = error.localizedDescription
                    }
                    task = current
                }
            }
        }
        // A cancel the user asked for is not a failure of the batch.
        failed = showsFileNotice || (task.map { $0.state == .failed || $0.state == .restartRequired } ?? true)
    }

    func showSavedTransfers() {
        guard let api = api as? TerminalFileAPI, let scope = api.streamRecovery,
              let host = api.remoteHost, !running else { return }
        recoveryPresented = true
        recoveryLoading = true
        recoveryRows = []
        recoveryIssue = nil
        Task { [weak self] in
            let result = await Task.detached { Result { try scope.disk.scan() } }.value
            guard let self, self.sessionID == api.terminal, self.recoveryPresented else { return }
            self.recoveryLoading = false
            switch result {
            case .success(let contents):
                self.recoveryRows = contents.records.compactMap { record in
                    guard record.service == scope.service, record.host == host else { return nil }
                    return RecoveryRow(checkpoint: record)
                }
                if contents.unreadable > 0 {
                    self.recoveryIssue = L("部分文件传输记录无法读取。")
                }
            case .failure(let error):
                self.recoveryIssue = error.localizedDescription
            }
        }
    }

    func inspectSavedTransfer(_ id: UUID) {
        guard let api = api as? TerminalFileAPI, !running,
              let index = recoveryRows.firstIndex(where: { $0.id == id }),
              !recoveryRows[index].checking else { return }
        let saved = recoveryRows[index].checkpoint
        recoveryRows[index].checking = true
        recoveryRows[index].result = nil
        recoveryRows[index].error = nil
        Task { [weak self] in
            let result: Result<StreamRecoveryInspection, any Error>
            do { result = .success(try await api.inspectSaved(saved)) }
            catch { result = .failure(error) }
            guard let self, self.sessionID == api.terminal,
                  let index = self.recoveryRows.firstIndex(where: { $0.id == id }) else { return }
            self.recoveryRows[index].checking = false
            switch result {
            case .success(let inspection): self.recoveryRows[index].result = inspection
            case .failure(let error): self.recoveryRows[index].error = error.localizedDescription
            }
        }
    }

    func resumeSavedTransfer(_ id: UUID) {
        guard let api = api as? TerminalFileAPI, let host = api.remoteHost, !running,
              let row = recoveryRows.first(where: { $0.id == id }), row.result?.canResume == true else { return }
        let record = row.checkpoint
        let direction: FileSide = record.upload ? .local : .remote
        let source = record.upload ? record.localPath : record.remotePath
        let destination = record.upload ? record.remotePath : record.localPath
        var file = TransferFile(id: id, direction: direction, source: source, destination: destination,
                                fileName: record.name, resumeCapable: true, replace: record.replace,
                                revision: api.revision, terminal: api.terminal, knownSize: row.result?.total)
        file.state = .resuming
        task = TransferTask(id: UUID(), direction: direction, host: host, fileName: record.name,
                            destination: FilePath.parent(destination), itemCount: 1, files: [file], activeFileID: id)
        recoveryPresented = false
        transferring = true
        start { [weak self] in
            guard let self else { return }
            try await self.copyFile(direction: direction, from: source, to: destination,
                                    fileName: record.name, replace: record.replace, resumeCapable: true,
                                    api: api, reuse: id, restoring: record)
            self.status = L("\(file.label)完成 · \(file.fileName)")
        }
    }

    // Parking keeps the original transfer and the durable queue claim together.
    // Only the same live attachment can restore them without going through recovery.
    struct ParkedDirectory {
        let task: TransferTask
        let run: DirectoryTransferRun
        let checkpoint: DirectoryQueueProgress?
    }

    func parkDirectory() -> ParkedDirectory? {
        guard !running, let task, !task.isRunning, let run = directoryRun,
              task.id == run.taskID, run.remaining > 0, directoryPreview == nil else { return nil }
        let saved = ParkedDirectory(task: task, run: run, checkpoint: directoryCheckpoint)
        self.task = nil
        directoryRun = nil
        directoryCheckpoint = nil
        status = nil
        failed = false
        return saved
    }

    func restoreParked(_ saved: ParkedDirectory) -> Bool {
        guard !running, directoryPreview == nil, sessionID == saved.run.terminal,
              directoryCheckpoint == nil, (directoryRun?.remaining ?? 0) == 0 else { return false }
        task = saved.task
        directoryRun = saved.run
        directoryCheckpoint = saved.checkpoint
        status = nil
        failed = false
        return true
    }

    /// Drops a finished task from the summary. A running one is left alone:
    /// folding the strip must never cancel work.
    func dismissTask(_ id: UUID) {
        guard task?.id == id, task?.isRunning != true else { return }
        if let checkpoint = directoryCheckpoint {
            do { try directoryQueueStore?.discard(checkpoint.id) }
            catch { report(error); return }
            directoryCheckpoint = nil
        }
        task = nil
        directoryRun = nil
    }

    func transfer(_ plan: FileTransferPlan, host: String) {
        guard let api, connected, !running, directoryPreview == nil, fileConflict == nil else { return }
        if directoryRun?.remaining ?? 0 > 0 {
            note(L("请继续现有目录任务，或先清除它的摘要。"))
            return
        }
        if plan.entries.count == 1, let source = plan.entries.first, plan.replacing.contains(source.id) {
            guard source.kind == .regular, FilePath.validName(source.name),
                  let target = browser(plan.direction.other).entries.first(where: { $0.id == source.id }),
                  target.kind == .regular else {
                report(TerminalFileConflict.changed)
                return
            }
            let conflict = TerminalFileConflict(plan: plan, host: host, attachment: fileAttachment,
                                                source: source, destination: target)
            compareFileConflict(conflict, using: api)
            return
        }
        startTransfer(plan, host: host, using: api)
    }

    func recheckFileConflict() {
        guard let conflict = fileConflict, !conflict.checking, let api else { return }
        compareFileConflict(conflict, using: api)
    }

    func confirmFileConflict() {
        guard let conflict = fileConflict, !conflict.checking, conflict.comparison != nil, let api else { return }
        compareFileConflict(conflict, using: api, decision: .overwrite)
    }

    func skipIdenticalFileConflict() {
        guard let conflict = fileConflict, !conflict.checking,
              conflict.comparison?.contentsMatch == true, let api else { return }
        compareFileConflict(conflict, using: api, decision: .skipIdentical)
    }

    func cancelFileConflict() {
        fileConflictWork?.cancel()
        fileConflictWork = nil
        fileConflict = nil
    }

    func locateFileConflict() {
        guard let conflict = fileConflict, conflict.attachment == fileAttachment else { return }
        cancelFileConflict()
        let target = conflict.destination
        navigate(target.side, target.directory, reveal: target.entry.id)
    }

    private enum FileConflictDecision { case overwrite, skipIdentical }

    private func compareFileConflict(_ conflict: TerminalFileConflict, using api: any TerminalFileTransport,
                                     decision: FileConflictDecision? = nil) {
        var pending = conflict
        pending.checking = true
        pending.comparison = nil
        pending.message = nil
        fileConflict = pending
        fileConflictWork = Task { [weak self] in
            guard let self else { return }
            do {
                try requireFileConflict(conflict, inCurrentDirectories: true)
                let comparison = try await conflict.inspect(using: api)
                guard fileConflict?.id == conflict.id, !Task.isCancelled else { return }
                try requireFileConflict(conflict, inCurrentDirectories: true)
                pending.checking = false
                pending.comparison = comparison
                if let previous = conflict.comparison, previous != comparison {
                    pending.message = TerminalFileConflict.changed.message
                } else if conflict.comparison != nil, let decision {
                    fileConflictWork = nil
                    fileConflict = nil
                    switch decision {
                    case .overwrite:
                        startTransfer(conflict.plan, host: conflict.host, using: api, conflict: pending)
                    case .skipIdentical:
                        note(L("已跳过相同文件：\(conflict.source.entry.name)"))
                    }
                    return
                }
            } catch {
                guard fileConflict?.id == conflict.id, !Task.isCancelled else { return }
                pending.checking = false
                pending.comparison = nil
                pending.message = error.localizedDescription
            }
            fileConflict = pending
            fileConflictWork = nil
        }
    }

    private func requireFileConflict(_ conflict: TerminalFileConflict, inCurrentDirectories: Bool) throws {
        try Task.checkCancellation()
        try requireTransfer()
        guard conflict.attachment == fileAttachment else { throw TerminalFileConflict.changed }
        if inCurrentDirectories {
            guard !running, directoryPreview == nil,
                  (directoryRun?.remaining ?? 0) == 0,
                  browser(conflict.source.side).isSettled(at: conflict.source.directory),
                  browser(conflict.destination.side).isSettled(at: conflict.destination.directory) else {
                throw TerminalFileConflict.changed
            }
        }
    }

    private func startTransfer(_ plan: FileTransferPlan, host: String, using api: any TerminalFileTransport,
                               conflict: TerminalFileConflict? = nil) {
        if canMergeDirectories && plan.entries.contains(where: \.isDirectory) {
            prepareDirectory(plan, host: host, api: api)
            return
        }
        directoryRun = nil
        guard !plan.entries.isEmpty else { return }
        transferring = true
        let taskID = UUID()
        let names = plan.entries.map(\.name)
        // Only regular files get a record up front. Directories are expanded
        // lazily so they never leave permanent `.waiting` placeholder records.
        let files = plan.entries.filter { !$0.isDirectory }.map { entry in
            TransferFile(
                id: UUID(), direction: plan.direction,
                source: FilePath.join(plan.source, entry.name),
                destination: FilePath.join(plan.destination, entry.name),
                fileName: entry.name, resumeCapable: api.supportsResume,
                replace: plan.replacing.contains(entry.id),
                revision: api.revision, terminal: api.terminal,
                knownSize: conflict?.comparison?.source.entry.size ?? entry.size,
                sourceVersion: conflict?.comparison?.source.version ?? FileVersionHint(entry),
                destinationVersion: conflict?.comparison?.destination.version ?? plan.destinationVersions[entry.id],
                conflict: conflict)
        }
        task = TransferTask(
            id: taskID, direction: plan.direction, host: host,
            fileName: names.count == 1 ? names[0] : L("\(names[0]) 等 \(names.count) 项"),
            destination: plan.destination, itemCount: plan.entries.count, files: files
        )
        start { [weak self] in
            guard let self else { return }
            var count = 0
            do {
                for (offset, entry) in plan.entries.enumerated() {
                    try requireTransfer()
                    status = "\(plan.label) \(offset + 1)/\(plan.entries.count) · \(entry.name)"
                    if entry.isDirectory {
                        let items = try await directoryPlan(plan.direction,
                                                            FilePath.join(plan.source, entry.name), api: api)
                        for (index, item) in items.enumerated() {
                            try requireTransfer()
                            let from = item.relative.isEmpty
                                ? FilePath.join(plan.source, entry.name)
                                : FilePath.join(FilePath.join(plan.source, entry.name), item.relative)
                            let to = item.relative.isEmpty
                                ? FilePath.join(plan.destination, entry.name)
                                : FilePath.join(FilePath.join(plan.destination, entry.name), item.relative)
                            status = "\(plan.label) \(offset + 1)/\(plan.entries.count) · \(index + 1)/\(items.count) · \(item.relative.isEmpty ? entry.name : item.relative)"
                            if item.directory {
                                try await transferStep {
                                    try await Self.apply(plan.direction.other, FileRequest(operation: .mkdir, path: to), api)
                                }
                            } else {
                                // A file discovered inside a directory gets its
                                // own record and its own transfer id, registered
                                // here so a later continue can find it.
                                let childID = record(direction: plan.direction, source: from,
                                                     destination: to,
                                                     fileName: item.relative.isEmpty ? entry.name : item.relative,
                                                     replace: false, resumeCapable: api.supportsResume,
                                                     api: api, knownSize: nil)
                                try await copyFile(direction: plan.direction, from: from, to: to,
                                                   fileName: item.relative.isEmpty ? entry.name : item.relative,
                                                   replace: false, resumeCapable: api.supportsResume,
                                                   api: api, reuse: childID)
                            }
                        }
                    } else {
                        try await transferStep(allowsWait: plan.entries.count > 1) {
                            // The record created above owns the id; the copy uses
                            // it rather than minting another, or a continue would
                            // ask for a partial never written under that name.
                            let recordID = record(direction: plan.direction,
                                                  source: FilePath.join(plan.source, entry.name),
                                                  destination: FilePath.join(plan.destination, entry.name),
                                                  fileName: entry.name,
                                                  replace: plan.replacing.contains(entry.id),
                                                  resumeCapable: api.supportsResume,
                                                  api: api, knownSize: entry.size)
                            try await copyFile(direction: plan.direction,
                                               from: FilePath.join(plan.source, entry.name),
                                               to: FilePath.join(plan.destination, entry.name),
                                               fileName: entry.name,
                                               replace: plan.replacing.contains(entry.id),
                                               resumeCapable: api.supportsResume, api: api,
                                               reuse: recordID)
                        }
                    }
                    count += 1
                }
                status = L("\(plan.label)完成 · \(count) 项")
            } catch {
                throw DaemonError(message: L("\(plan.label)已完成 \(count)/\(plan.entries.count) 项。\(error.localizedDescription)"))
            }
        }
    }

    /// Continue one interrupted file. The record's own id, paths, direction,
    /// overwrite decision, daemon revision and terminal are reused verbatim —
    /// nothing is re-derived from the panel's current location.
    func continueFile(_ fileID: UUID) {
        guard directoryRun == nil, let api, connected, !running, var current = task,
              let index = current.files.firstIndex(where: { $0.id == fileID }),
              current.files[index].canContinue else { return }
        let record = current.files[index]
        // The attachment must still be the one this file started on. A
        // same-named new terminal is a different terminal.
        guard record.revision == api.revision, record.terminal == api.terminal else {
            current.files[index].state = .restartRequired
            current.files[index].reason = L("原终端连接已失效，无法在这条连接上继续。请重新开始。")
            task = current
            return
        }
        current.files[index].state = .resuming
        current.files[index].reason = nil
        current.activeFileID = record.id
        task = current
        transferring = true
        failed = false
        status = L("继续\(record.label) \(record.fileName)")
        start { [weak self] in
            guard let self else { return }
            try await self.copyFile(direction: record.direction,
                                    from: record.source, to: record.destination,
                                    fileName: record.fileName, replace: record.replace,
                                    resumeCapable: record.resumeCapable, api: api,
                                    reuse: record.id)
            if let index = self.task?.files.firstIndex(where: { $0.id == record.id }) {
                self.status = L("\(record.label)完成 · \(record.fileName)")
                self.task?.files[index].state = .done
            }
        }
    }

    /// Continue every file that can be continued or has not yet started, in
    /// order. Files already done are never copied again, and one failure stops
    /// the run while preserving every remaining item's state.
    func continueResumable() {
        guard directoryRun == nil, let api, connected, !running, var current = task else { return }
        let pending = current.files.filter { $0.canContinue || $0.state == .waiting }
        guard !pending.isEmpty else { return }
        current.batchFailure = nil
        current.batchCancelled = false
        current.batchUnconfirmed = false
        task = current
        transferring = true
        failed = false
        status = L("继续\(pending[0].label) \(pending.count) 项")
        start { [weak self] in
            guard let self else { return }
            for record in pending {
                try self.requireTransfer()
                guard var current = self.task,
                      let index = current.files.firstIndex(where: { $0.id == record.id }) else { return }
                let row = current.files[index]
                let isResume = row.canContinue
                let isWaiting = row.state == .waiting
                guard isResume || isWaiting else { continue }
                guard row.revision == api.revision, row.terminal == api.terminal else {
                    current.files[index].state = .restartRequired
                    current.files[index].reason = L("原终端连接已失效，无法在这条连接上继续。请重新开始。")
                    self.task = current
                    throw DaemonError(message: L("原终端连接已失效，无法在这条连接上继续。请重新开始。"))
                }
                current.files[index].state = isResume ? .resuming : .transferring
                current.files[index].reason = nil
                current.activeFileID = row.id
                self.task = current
                try await self.copyFile(direction: row.direction, from: row.source,
                                        to: row.destination, fileName: row.fileName,
                                        replace: row.replace, resumeCapable: row.resumeCapable,
                                        api: api, reuse: row.id)
                if let index = self.task?.files.firstIndex(where: { $0.id == row.id }) {
                    self.task?.files[index].state = .done
                }
            }
            self.status = L("\(current.label)继续完成 · \(pending.count) 项")
        }
    }

    /// Start this file over with a brand-new transfer id. The old partial stays
    /// where it is: the daemon owns it and no cleanup route exists, so the
    /// client must not guess.
    func restartFile(_ fileID: UUID) {
        guard directoryRun == nil, let api, connected, !running, var current = task,
              let index = current.files.firstIndex(where: { $0.id == fileID }),
              current.files[index].canRestart else { return }
        let record = current.files[index]
        if api.supportsClientStream || record.conflict != nil {
            navigate(record.direction, FilePath.parent(record.source))
            navigate(record.direction.other, FilePath.parent(record.destination))
            note(L("请重新选择文件并确认目标。"))
            return
        }
        guard record.revision == api.revision, record.terminal == api.terminal else {
            current.files[index].state = .restartRequired
            current.files[index].reason = L("原终端连接已失效。请关闭此摘要并重新发起传输。")
            task = current
            return
        }
        let replacement = TransferFile(
            id: UUID(), direction: record.direction, source: record.source,
            destination: record.destination, fileName: record.fileName,
            resumeCapable: record.resumeCapable, replace: record.replace,
            revision: record.revision, terminal: record.terminal, knownSize: record.knownSize)
        current.files[index] = replacement
        current.activeFileID = replacement.id
        task = current
        transferring = true
        failed = false
        status = L("重新开始\(replacement.label) \(replacement.fileName)")
        start { [weak self] in
            guard let self else { return }
            try await self.copyFile(direction: replacement.direction,
                                    from: replacement.source, to: replacement.destination,
                                    fileName: replacement.fileName, replace: replacement.replace,
                                    resumeCapable: replacement.resumeCapable, api: api,
                                    reuse: replacement.id)
            if let index = self.task?.files.firstIndex(where: { $0.id == replacement.id }) {
                self.status = L("\(replacement.label)完成 · \(replacement.fileName)")
                self.task?.files[index].state = .done
            }
        }
    }

    var streamRequiresNewSelection: Bool { api?.supportsClientStream == true }

    func verifyTransfer() {
        guard let task, !running,
              let row = task.files.first(where: { $0.state == .unconfirmed }),
              let api, row.revision == api.revision, row.terminal == api.terminal else {
            if let task { navigate(task.direction.other, browser(task.direction.other).path) }
            return
        }
        start { [weak self] in
            guard let self else { return }
            do {
                guard let result = try await api.verify(row.id) else {
                    self.navigate(task.direction.other, self.browser(task.direction.other).path)
                    return
                }
                guard let index = self.task?.files.firstIndex(where: { $0.id == row.id }) else { return }
                switch result {
                case .finished(let receipt):
                    self.task?.files[index].state = .done
                    self.task?.files[index].bytes = receipt.bytes ?? 0
                    self.task?.files[index].total = receipt.bytes
                    self.task?.files[index].reason = nil
                    self.navigate(task.direction.other, self.browser(task.direction.other).path)
                case .staged:
                    self.task?.files[index].state = .resumable
                    self.task?.files[index].reason = nil
                }
            } catch {
                self.recordFailure(error, id: row.id, fileName: row.fileName)
                throw error
            }
        }
    }

    func cancelTransfer() {
        guard transferring, !stopping else { return }
        stopping = true
        do { try saveDirectoryProgress { $0.paused = true } }
        catch { report(error) }
        rateWaits.values.forEach { $0.cancel() }
        if var current = task {
            for index in current.files.indices where transferIDs.contains(current.files[index].id) {
                current.files[index].state = .cancelling
            }
            task = current
        }
        guard let api else { return }
        for id in transferIDs {
            Task {
                do {
                    try await api.cancel(id)
                } catch let error as DaemonError where error.status == 404 {
                    // Polling tries again once it sees the transfer register.
                } catch {
                    if transferIDs.contains(id) { note(error.localizedDescription) }
                }
            }
        }
    }

    // MARK: - Ordinary directory transfer

    func previewBrowserTransfer(_ plan: FileTransferPlan, host: String) {
        guard let api, connected, canMergeDirectories, !running, !plan.entries.isEmpty else { return }
        prepareDirectory(plan, host: host, api: api)
    }

    private func prepareDirectory(_ plan: FileTransferPlan, host: String, api: any TerminalFileTransport) {
        transferring = true
        start { [weak self] in
            guard let self else { return }
            let localTarget = plan.direction.other == .local
            var names = DirectoryTargetNames(local: localTarget)
            if localTarget {
                let url = URL(fileURLWithPath: plan.destination, isDirectory: true)
                names.caseSensitive = try url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
                    .volumeSupportsCaseSensitiveNames ?? false
            }
            let preview = try await DirectoryTransferPreview.build(
                plan: plan, host: host, terminal: api.terminal, revision: api.revision, targetNames: names,
                matchSelectedVersion: self.backgroundTargetIsCurrent != nil, list: { side, path in try await self.directoryList(side, path, api) },
                fingerprint: { side, path in
                    try await self.transferStep {
                        switch side {
                        case .local:
                            return try await Task.detached { try DirectoryLocalFingerprint.read(path) }.value
                        case .remote:
                            let result = try await api.run(FileRequest(operation: .directoryFingerprint, path: path))
                            guard let sha = result.sha256 else {
                                throw DaemonError(message: L("无法核对目标文件：\(path)"))
                            }
                            return sha
                        }
                    }
                })
            try self.requireTransfer()
            self.directoryPreview = preview
            self.status = L("目录传输已准备")
        }
    }

    func cancelDirectoryPreview() { directoryPreview = nil }

    func confirmDirectoryTransfer(_ choices: [Int: DirectoryTransferPreview.Decision]) {
        guard let preview = directoryPreview, let api, connected, !running,
              api.revision == preview.revision, api.terminal == preview.terminal else { return }
        do { try requireTransfer() }
        catch { directoryPreview = nil; report(error); return }
        // Background windows can outlive the terminal that launched them.
        // Keep a durable queue before allowing any step to write.
        if backgroundTargetIsCurrent != nil, directoryQueueStore?.profile == nil {
            directoryPreview = nil
            report(DirectoryQueueIssue.stale)
            return
        }
        let result: (steps: [DirectoryTransferStep], skipped: Int)
        do { result = try preview.resolve(choices) }
        catch { report(error); return }
        directoryPreview = nil
        let names = preview.plan.entries.map(\.name)
        let files = result.steps.filter { $0.kind == .file }.map { step in
            TransferFile(id: step.id, direction: preview.plan.direction, source: step.source,
                         destination: step.destination, fileName: step.relativePath,
                         resumeCapable: api.supportsResume, replace: step.overwriteSHA256 != nil,
                         revision: api.revision, terminal: api.terminal, knownSize: step.version.size,
                         sourceVersion: step.version, destinationVersion: step.targetVersion)
        }
        let transfer = TransferTask(id: UUID(), direction: preview.plan.direction, host: preview.host,
            fileName: names.count == 1 ? names[0] : L("\(names[0]) 等 \(names.count) 项"),
            destination: preview.plan.destination, itemCount: result.steps.count, files: files,
            directoryRemaining: result.steps.count, directorySkipped: result.skipped)
        if !result.steps.isEmpty, let store = directoryQueueStore, store.profile != nil {
            do {
                guard let hostKey, !hostKey.isEmpty, let directoryQueueRoute,
                      directoryQueueHost == preview.host else { throw DirectoryQueueIssue.stale }
                let saved = SavedTerminalDirectory(host: preview.host, routeDigest: directoryQueueRoute,
                    hostKey: hostKey, name: transfer.fileName, direction: transfer.direction,
                    destination: transfer.destination, steps: result.steps, skipped: result.skipped)
                directoryCheckpoint = try store.start(id: transfer.id, plan: .terminal(saved),
                    serviceInstance: directoryQueueInstance)
            } catch { report(error); return }
        }
        task = transfer
        directoryRun = DirectoryTransferRun(taskID: transfer.id, direction: transfer.direction,
            destination: transfer.destination, steps: result.steps, skipped: result.skipped,
            hostKey: hostKey, terminal: api.terminal)
        if result.steps.isEmpty {
            status = L("已传输 0 项，跳过 \(result.skipped) 项")
        } else {
            runDirectory(api, checking: false)
        }
    }

    func continueDirectoryTransfer() {
        guard let api, canContinueDirectory else { return }
        runDirectory(api, checking: true)
    }

    private func runDirectory(_ api: any TerminalFileTransport, checking: Bool) {
        guard let run = directoryRun, task?.id == run.taskID else { return }
        if directoryCheckpoint?.paused == true {
            do { try saveDirectoryProgress { $0.paused = false } }
            catch { report(error); return }
        }
        transferring = true
        task?.directoryRunning = true
        task?.batchFailure = nil
        task?.batchCancelled = false
        task?.batchUnconfirmed = false
        start { [weak self] in
            guard let self else { return }
            var item = run.next < run.steps.count ? run.steps[run.next].relativePath : ""
            do {
                if checking {
                    _ = try await self.directoryList(run.direction.other, run.destination, api)
                    // Finished directories are verified as parents. A removed directory cannot
                    // be silently recreated with some of its completed children now missing.
                    for step in run.steps.prefix(run.next) where step.kind != .file {
                        item = step.relativePath
                        _ = try await self.directoryList(run.direction.other, step.destination, api)
                    }
                }
                var next = run.next
                while next < run.steps.count {
                    try self.requireTransfer()
                    let step = run.steps[next]
                    item = step.relativePath
                    let upperBound = self.directoryGroupEnd(run, from: next)
                    if upperBound == next + 1 {
                        self.status = "\(run.direction == .local ? L("上传") : L("下载")) \(next + 1)/\(run.steps.count) · \(item)"
                        try await self.executeDirectoryStep(run, index: next, api: api)
                    } else {
                        self.status = L("并行传输 \(next + 1)–\(upperBound)/\(run.steps.count) 项")
                        try await self.executeDirectoryGroup(run, indices: next..<upperBound, api: api)
                    }
                    next = upperBound
                    self.directoryRun?.next = next
                    self.directoryRun?.attempted = false
                    self.directoryRun?.mkdirUnconfirmed = false
                    self.task?.directoryRemaining = run.steps.count - next
                }
                if let checkpoint = self.directoryCheckpoint {
                    if checkpoint.unresolved == 0 {
                        try self.directoryQueueStore?.discard(checkpoint.id)
                        self.directoryCheckpoint = nil
                    } else {
                        self.detachDirectoryQueue = true
                    }
                    self.status = L("已完成 \(checkpoint.completed)/\(run.steps.count) 项 · \(checkpoint.unresolved) 项待核对")
                } else {
                    self.status = L("已传输 \(run.steps.count) 项，跳过 \(run.skipped) 项")
                }
            } catch {
                let groupFailure = error as? DirectoryGroupFailure
                let path = groupFailure.map { run.steps[$0.index].relativePath } ?? item
                let cause = groupFailure?.error ?? error
                throw DaemonError(message: L("\(path) · \(cause.localizedDescription)"),
                                  kind: (cause as? DaemonError)?.kind ?? .diagnostic)
            }
        }
    }

    private func directoryGroupEnd(_ run: DirectoryTransferRun, from index: Int) -> Int {
        guard directoryConcurrency > 1, run.steps[index].kind == .file else { return index + 1 }
        let end = min(index + directoryConcurrency, run.steps.count)
        return (index..<end).first { run.steps[$0].kind != .file } ?? end
    }

    private func executeDirectoryStep(_ run: DirectoryTransferRun, index: Int,
                                      api: any TerminalFileTransport) async throws {
        try requireTransfer()
        switch directoryCheckpoint?[index] {
        case .succeeded, .unknown, .cancelled: return
        default:
            try await runDirectoryStep(run.steps[index], direction: run.direction, index: index, api: api)
            try saveDirectoryProgress { $0[index] = .succeeded }
        }
    }

    private func executeDirectoryGroup(_ run: DirectoryTransferRun, indices: Range<Int>,
                                       api: any TerminalFileTransport) async throws {
        // Each file owns its checkpoint and transfer ID. Wait for all active
        // steps to settle before moving on to another group or a directory.
        let failure = await withTaskGroup(of: DirectoryGroupFailure?.self) { group in
            for index in indices {
                group.addTask {
                    do {
                        try await self.executeDirectoryStep(run, index: index, api: api)
                        return nil
                    } catch {
                        return DirectoryGroupFailure(index: index, error: error)
                    }
                }
            }
            var first: DirectoryGroupFailure?
            for await failure in group {
                if let failure, first.map({ failure.index < $0.index }) ?? true { first = failure }
            }
            return first
        }
        if let failure { throw failure }
    }

    private struct DirectoryGroupFailure: Error {
        let index: Int
        let error: any Error
    }

    private func runDirectoryStep(_ step: DirectoryTransferStep, direction: FileSide, index: Int,
                                  api: any TerminalFileTransport) async throws {
        let target = direction.other
        if step.kind == .existingDirectory || (step.kind == .createDirectory && directoryRun?.mkdirUnconfirmed == true) {
            let parent = try await directoryList(target, FilePath.parent(step.destination), api)
            let name = Data((step.destination as NSString).lastPathComponent.utf8)
            if parent.entries.first(where: { $0.id == name })?.isDirectory == true {
                _ = try await directoryList(target, step.destination, api)
                return
            }
            if step.kind == .existingDirectory {
                throw DaemonError(message: L("目标目录已变化：\(step.destination)"))
            }
            if directoryCheckpoint?[index] == .sent { throw DirectoryQueueIssue.uncertainDirectory }
        }
        if step.kind == .createDirectory {
            try await transferStep {
                do {
                    try saveDirectoryProgress { $0[index] = .sent }
                    try await Self.apply(target, FileRequest(operation: .mkdir, path: step.destination,
                                         directoryCopy: DirectoryCopyCondition(source: nil, overwriteHash: nil)), api)
                } catch let error as DaemonError {
                    if error.kind == .resultUnknown {
                        directoryRun?.mkdirUnconfirmed = true
                    } else if error.status == 429 && error.sftpRetryAfterSecs != nil {
                        try saveDirectoryProgress { $0[index] = .waiting }
                    }
                    throw error
                }
            }
            return
        }

        if (directoryConcurrency == 1 && directoryRun?.attempted == true) || directoryCheckpoint?[index] == .sent,
           try await reconcileDirectoryFile(step, api: api) { return }
        // The daemon rechecks these paths and pinned overwrite contents at the
        // filesystem write boundary, after authorization has completed.
        try await transferStep {
            let previouslySent = directoryCheckpoint?[index] == .sent
            try saveDirectoryProgress { $0[index] = .sent }
            if directoryConcurrency == 1 { directoryRun?.attempted = true }
            do {
                try await copyFile(direction: direction, from: step.source, to: step.destination,
                               fileName: step.relativePath, replace: step.overwriteSHA256 != nil,
                               resumeCapable: api.supportsResume, api: api, reuse: step.id,
                               directoryCopy: DirectoryCopyCondition(source: step.version,
                                                                    overwriteHash: step.overwriteSHA256))
            } catch let failure as DaemonError where !previouslySent && failure.kind == .response &&
                failure.status == 429 && failure.sftpRetryAfterSecs != nil {
                try saveDirectoryProgress { $0[index] = .waiting }
                throw failure
            }
        }
    }

    private func reconcileDirectoryFile(_ step: DirectoryTransferStep, api: any TerminalFileTransport) async throws -> Bool {
        let receipt = try await transferStep { try await api.directoryReceipt(step.id) }
        guard let index = task?.files.firstIndex(where: { $0.id == step.id }) else { return false }
        switch receipt?.status {
        case .succeeded:
            task?.files[index].state = .done
            let bytes = receipt?.bytes ?? step.version.size
            task?.files[index].bytes = bytes
            task?.files[index].total = bytes
            task?.files[index].reason = nil
            return true
        case .running, .active:
            throw DaemonError(message: L("上次传输尚未结算，请稍后再次核对。"))
        case .unknown:
            throw DaemonError(message: L("无法确认上次写入，请先核对目标文件。"), kind: .resultUnknown)
        case nil where task?.files[index].state == .unconfirmed ||
            (directoryCheckpoint != nil && task?.files[index].state != .waiting):
            throw DaemonError(message: L("无法确认上次写入，请先核对目标文件。"), kind: .resultUnknown)
        case .failed, .paused, nil:
            task?.files[index].state = .resuming
            return false
        }
    }

    private func directoryList(_ side: FileSide, _ path: String, _ api: any TerminalFileTransport) async throws -> FileListing {
        try await DirectoryTransferPreview.checkedListing(side, path) { side, path in
            try await self.transferStep { try await Self.list(side, path, api) }
        }
    }

    // MARK: - Preview

    /// Opens a read-only preview for one regular file. Returns the request it
    /// created, or nil when there is nothing to preview.
    ///
    /// A local preview needs no daemon and no connection, so it stays available
    /// when the terminal is down or the daemon is old. A remote one needs both
    /// the capability and a live attachment.
    @discardableResult
    func previewFile(_ side: FileSide, entry: FileEntry) -> FilePreviewRequest? {
        guard let request = makePreviewRequest(side, entry,
                                               revision: api?.revision ?? UUID(),
                                               terminal: side == .remote ? api?.terminal : nil)
        else { return nil }
        let capabilities = api?.capabilities ?? []
        switch FilePreviewPlanner.plan(
            side: side, path: request.path, size: entry.size, kind: entry.kind,
            capabilities: capabilities, attachmentBusy: transferring) {
        case .metadataOnly(let content):
            preview.present(request, content: content)
        case .unavailable(let failure):
            preview.present(request, content: .unreadable(failure))
        case .local(let path):
            openLocal(request, path: path)
        case .remote(let path):
            guard let api else {
                preview.present(request, content: .unreadable(.disconnected))
                return request
            }
            preview.present(request) {
                let result = try await api.read(path, maxBytes: FilePreviewPlanner.byteLimit)
                return RemotePreviewInterpretation.interpret(result)
            }
        }
        return request
    }

    /// Preview by absolute path, for a local file whose row is not in a listing
    /// (the "in Finder" style entry points still go through the same gates).
    @discardableResult
    func previewLocal(path: String, name: String, size: UInt64?) -> FilePreviewRequest? {
        guard let request = makePreviewRequest(.local, path: path, name: name, size: size,
                                              modified: nil, revision: UUID(), terminal: nil)
        else { return nil }
        if let size, size > FilePreviewPlanner.byteLimit {
            preview.present(request, content: .truncated(size: size))
        } else {
            openLocal(request, path: path)
        }
        return request
    }

    private func makePreviewRequest(_ side: FileSide, _ entry: FileEntry,
                                    revision: UUID, terminal: UUID?) -> FilePreviewRequest? {
        makePreviewRequest(side, path: FilePath.join(browser(side).path, entry.name),
                           name: entry.name, size: entry.size, modified: entry.modifiedUnix,
                           revision: revision, terminal: terminal)
    }

    private func makePreviewRequest(_ side: FileSide, path: String, name: String, size: UInt64?,
                                    modified: Double?, revision: UUID,
                                    terminal: UUID?) -> FilePreviewRequest? {
        // The path must be the confirmed one the listing shows, not an
        // uncommitted draft in the path box.
        guard FilePath.shellQuoted(path) != nil else { return nil }
        return FilePreviewRequest(id: UUID(), side: side, path: path, name: name,
                                  listedSize: size, listedModified: modified,
                                  revision: revision, terminal: terminal)
    }

    private func openLocal(_ request: FilePreviewRequest, path: String? = nil) {
        let target = path ?? request.path
        let limit = FilePreviewPlanner.byteLimit
        preview.present(request) {
            try await Task.detached { LocalPreviewReader.read(path: target, limit: limit) }.value
        }
    }

    // MARK: - Internals

    private func start(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !running else { return }
        running = true
        status = L("正在处理…")
        failed = false
        work = Task { [weak self] in
            guard let self else { return }
            do { try await operation() }
            catch { report(error) }
            // Reset transfer flags only after `report(error)` has classified
            // pre-copy failures (such as directoryPlan or mkdir).
            transferring = false
            task?.directoryRunning = false
            if detachDirectoryQueue { releaseDirectoryQueue() }
            stopping = false
            progress = nil
            transferIDs.removeAll()
            running = false
            if backgroundTargetIsCurrent == nil {
                refresh(.local)
                // Refreshing immediately after stopping a rate wait would spend
                // another request in the same full window.
                if connected && (rateWaitDeadline.map { $0 <= .now } ?? true) {
                    refresh(.remote)
                }
            }
            work = nil
            if task != nil, backgroundTargetIsCurrent?() == true { backgroundRefresh?() }
        }
    }

    private func requireTransfer() throws {
        guard connected else { throw Self.disconnected }
        if let backgroundTargetIsCurrent, !backgroundTargetIsCurrent() {
            throw DirectoryQueueIssue.stale
        }
        if stopping { throw DaemonError(message: L("传输已停止，已完成的项目保留。")) }
    }

    private func transferStep<T>(allowsWait: Bool = true, _ operation: () async throws -> T) async throws -> T {
        let step = status
        var remainingWaits = 3
        while true {
            try requireTransfer()
            do {
                return try await operation()
            } catch let error as DaemonError {
                guard allowsWait, remainingWaits > 0, error.kind == .response, error.status == 429,
                      let seconds = error.sftpRetryAfterSecs, (1...300).contains(seconds) else { throw error }
                try requireTransfer()
                remainingWaits -= 1
                status = L("执行限额 · 等待 \(seconds) 秒后继续 · \(step ?? "")")
                let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
                rateWaitDeadline = deadline
                let waiter = Task { try await ContinuousClock().sleep(until: deadline) }
                let waitID = UUID()
                rateWaits[waitID] = waiter
                defer { rateWaits.removeValue(forKey: waitID) }
                do { try await waiter.value }
                catch {
                    try requireTransfer()
                    throw error
                }
                status = step
            }
        }
    }

    /// The record that owns one file's transfer id, created on first use.
    ///
    /// This is the only place a batch mints an id, so the id the summary froze
    /// is always the id the daemon sees — and the id a continue must reuse.
    private func record(direction: FileSide, source: String, destination: String,
                        fileName: String, replace: Bool, resumeCapable: Bool,
                        api: any TerminalFileTransport, knownSize: UInt64?) -> UUID {
        guard var current = task else { return UUID() }
        if let existing = current.files.first(where: {
            $0.direction == direction && $0.source == source && $0.destination == destination
        }) { return existing.id }
        let created = TransferFile(
            id: UUID(), direction: direction, source: source, destination: destination,
            fileName: fileName, resumeCapable: resumeCapable, replace: replace,
            revision: api.revision, terminal: api.terminal, knownSize: knownSize)
        current.files.append(created)
        task = current
        return created.id
    }

    /// Copies one file. `reuse` is the record id to use — an existing one for a
    /// continue, a fresh one otherwise. `resumeCapable` decides whether the
    /// first request already carries `resume: true`.
    private func copyFile(direction: FileSide, from source: String, to destination: String,
                          fileName: String, replace: Bool, resumeCapable: Bool,
                          api: any TerminalFileTransport, reuse: UUID? = nil,
                          restoring: StreamCheckpoint? = nil, directoryCopy: DirectoryCopyCondition? = nil) async throws {
        let id = reuse ?? UUID()
        let upload = direction == .local
        let row = task?.files.first(where: { $0.id == id })
        if let conflict = row?.conflict {
            do {
                guard let previous = conflict.comparison else { throw TerminalFileConflict.unverified }
                try requireFileConflict(conflict, inCurrentDirectories: false)
                if row?.state == .resuming {
                    let current = try await conflict.inspect(using: api)
                    try requireFileConflict(conflict, inCurrentDirectories: false)
                    guard current == previous else { throw TerminalFileConflict.changed }
                }
            } catch {
                recordFailure(error, id: id, fileName: fileName)
                if let index = task?.files.firstIndex(where: { $0.id == id }) {
                    task?.files[index].state = .restartRequired
                }
                throw error
            }
        }
        transferIDs.insert(id)
        progress = nil
        if var current = task {
            if let index = current.files.firstIndex(where: { $0.id == id }) {
                if current.files[index].state != .resuming {
                    current.files[index].state = .transferring
                }
                current.files[index].reason = nil
                current.files[index].bytes = nil
                current.files[index].total = nil
                task = current
            }
            if current.activeFileID != id {
                current.activeFileID = id
                task = current
            }
        }
        let poll = Task { [weak self] in
            var sentCancel = false
            while !Task.isCancelled {
                if let progress = try? await api.progress(id), let self, transferIDs.contains(id), !Task.isCancelled {
                    self.progress = progress
                    if var current = self.task,
                       let index = current.files.firstIndex(where: { $0.id == id }) {
                        // `bytes` already includes the resumed offset. It is
                        // stored as-is and never added to `resumedFrom` again.
                        current.files[index].bytes = progress.bytes
                        current.files[index].total = progress.total
                        current.files[index].resumedFrom = progress.resumedFrom
                        self.task = current
                    }
                    if self.stopping && !sentCancel {
                        sentCancel = true
                        try? await api.cancel(id)
                    }
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        defer {
            poll.cancel()
            transferIDs.remove(id)
            if transferIDs.isEmpty { progress = nil }
        }
        var request = FileRequest(operation: upload ? .upload : .download,
                                  path: upload ? destination : source,
                                  localPath: upload ? source : destination,
                                  transferId: id, replace: replace,
                                  directoryCopy: directoryCopy ?? row?.conflict?.comparison?.condition)
        // A resume-capable copy says so from its very first request: only that
        // makes the daemon keep an owned partial for a later continue.
        if resumeCapable { request.resume = true }
        if api.supportsClientStream, let row {
            request.sourceVersion = row.sourceVersion
            request.destinationVersion = row.destinationVersion
        }
        do {
            let result: FileResult
            if let restoring, let api = api as? TerminalFileAPI {
                result = try await api.resumeSaved(restoring)
            } else {
                result = try await api.run(request)
            }
            if var current = task, let index = current.files.firstIndex(where: { $0.id == id }) {
                current.files[index].state = .done
                current.files[index].resumedFrom = result.resumedFrom ?? current.files[index].resumedFrom
                // The terminal `bytes` counts only this request's copy, so the
                // file on disk is `resumedFrom + bytes`.
                current.files[index].bytes = (result.resumedFrom ?? 0) + (result.bytes ?? 0)
                current.files[index].total = current.files[index].bytes
                task = current
            }
        } catch let error as DaemonError {
            recordFailure(error, id: id, fileName: fileName)
            throw error
        } catch {
            recordFailure(error, id: id, fileName: fileName)
            throw error
        }
    }

    /// Records the outcome of a failed attempt using the one classifier, so a
    /// refusal, an interruption and an unknown reply can never be confused.
    private func recordFailure(_ error: any Error, id: UUID, fileName: String) {
        guard var current = task, let index = current.files.firstIndex(where: { $0.id == id }) else { return }
        current.files[index].reason = (error as? DaemonError)?.message ?? error.localizedDescription
        current.files[index].state = TransferFailure.classify(
            error, resumeCapable: current.files[index].resumeCapable, stopping: stopping)
        task = current
    }

    /// Test seams: the state machine is exercised without a daemon or a socket.
    /// Await the current operation, including error classification and cleanup.
    func waitForWorkForTest() async {
        await fileConflictWork?.value
        await work?.value
    }

    func seedForTest(task: TransferTask) { self.task = task }

    /// Marks one record resumable, for a fixture that constructs the partial
    /// and sidecar by hand instead of interrupting a real copy.
    func markResumableForTest(id: UUID) {
        guard var current = task, let index = current.files.firstIndex(where: { $0.id == id })
        else { return }
        current.files[index].state = .resumable
        task = current
    }
    func recordFailureForTest(_ error: any Error, id: UUID) { recordFailure(error, id: id, fileName: "") }

    private func markActiveStopped(error: any Error) {
        guard let current = task, let active = current.activeFileID,
              let index = current.files.firstIndex(where: { $0.id == active }) else { return }
        // Already terminal (cancelled, refused, unknown): re-classifying would
        // let a later wrapper overwrite the real reason.
        guard current.files[index].state == .transferring || current.files[index].state == .resuming
        else { return }
        recordFailure(error, id: active, fileName: "")
    }

    private struct CopyItem {
        let relative: String
        let directory: Bool
    }

    private func directoryPlan(_ side: FileSide, _ root: String, api: any TerminalFileTransport) async throws -> [CopyItem] {
        var items = [CopyItem(relative: "", directory: true)]
        var directories = [(relative: "", depth: 0)]
        var index = 0
        while index < directories.count {
            try requireTransfer()
            let (relative, depth) = directories[index]
            index += 1
            guard depth < 64 else { throw DaemonError(message: L("目录深度超过 64 层。")) }
            let path = relative.isEmpty ? root : FilePath.join(root, relative)
            let listing = try await transferStep { try await Self.list(side, path, api) }
            for entry in listing.entries {
                guard entry.transferable else {
                    throw DaemonError(message: L("目录包含符号链接或特殊文件「\(entry.name)」。"))
                }
                let next = relative.isEmpty ? entry.name : FilePath.join(relative, entry.name)
                items.append(CopyItem(relative: next, directory: entry.isDirectory))
                if entry.isDirectory { directories.append((next, depth + 1)) }
                guard items.count <= 10_000 else { throw DaemonError(message: L("单个目录最多传输 10,000 项。")) }
            }
        }
        return items
    }

    private static var disconnected: DaemonError {
        DaemonError(message: L("此终端已断开。请重新连接后核对文件。"))
    }

    private static func list(_ side: FileSide, _ path: String, _ api: (any TerminalFileTransport)?) async throws -> FileListing {
        let listing: FileListing
        if side == .remote {
            guard let api else { throw disconnected }
            listing = try await api.list(path)
        } else {
            listing = try await Task.detached { try LocalFiles.list(path) }.value
        }
        return FileListing(path: listing.path, entries: FileEntrySort.sorted(listing.entries, by: .default))
    }

    private static func apply(_ side: FileSide, _ request: FileRequest, _ api: (any TerminalFileTransport)?) async throws {
        if side == .remote {
            guard let api else { throw disconnected }
            _ = try await api.run(request)
        } else {
            try await Task.detached { try LocalFiles.change(request) }.value
        }
    }
}

enum LocalFiles {
    private static let fields: Set<URLResourceKey> = [
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey
    ]

    static func list(_ path: String) throws -> FileListing {
        let absolute = NSString(string: path).expandingTildeInPath
        guard absolute.hasPrefix("/") else {
            throw DaemonError(message: L("请输入本机绝对路径。"), code: "local_absolute_path_required")
        }
        // Foundation can shorten /private/tmp to /tmp. Keep the physical path
        // used by F_GETPATH and the peer's canonical parent check through preview.
        guard let physical = Darwin.realpath(absolute, nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { free(physical) }
        guard let canonical = String(validatingCString: physical) else { throw POSIXError(.EILSEQ) }
        let url = URL(fileURLWithPath: canonical, isDirectory: true)
        let entries = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(fields))
        return FileListing(path: canonical, entries: try entries.map(entry))
    }

    static func entry(_ url: URL) throws -> FileEntry {
        let attributes = try url.resourceValues(forKeys: fields)
        let kind: FileEntry.Kind
        if attributes.isSymbolicLink == true { kind = .symlink }
        else if attributes.isDirectory == true { kind = .directory }
        else if attributes.isRegularFile == true { kind = .regular }
        else { kind = .other }
        return FileEntry(name: url.lastPathComponent, kind: kind,
                         size: attributes.fileSize.flatMap(UInt64.init(exactly:)),
                         modifiedUnix: attributes.contentModificationDate?.timeIntervalSince1970)
    }

    static func change(_ request: FileRequest) throws {
        let manager = FileManager.default
        let url = URL(fileURLWithPath: request.path)
        switch request.operation {
        case .mkdir:
            if request.directoryCopy != nil {
                try DirectoryLocalCreate.run(request.path)
                return
            }
            // Foundation can regard an existing directory as success. mkdir
            // returns EEXIST so a recursive copy never merges into that tree.
            guard Darwin.mkdir(request.path, 0o777) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        case .rename:
            guard let target = request.to else { throw CocoaError(.fileWriteInvalidFileName) }
            guard renameatx_np(AT_FDCWD, request.path, AT_FDCWD, target, UInt32(RENAME_EXCL)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        case .remove:
            try manager.removeItem(at: url)
        default:
            throw CocoaError(.featureUnsupported)
        }
    }
}

extension TerminalFiles {
    var savedDirectoryQueues: [SavedDirectoryQueue] {
        directoryQueueStore?.saved.filter {
            if case let .terminal(saved) = $0.record.plan { return saved.host == directoryQueueHost }
            return false
        } ?? []
    }

    var canCheckDirectoryQueue: Bool {
        connected && canMergeDirectories && !running && (directoryRun?.remaining ?? 0) == 0 && directoryPreview == nil &&
            hostKey != nil && directoryQueueRoute != nil
    }

    func bindDirectoryRecovery(_ store: DirectoryQueueRecovery, host: String, routeDigest: String?,
                               instance: String?, verify: @escaping @MainActor () async throws -> String) {
        directoryQueueStore = store
        directoryQueueHost = host
        directoryQueueRoute = routeDigest
        directoryQueueInstance = instance
        verifyDirectoryQueueRoute = verify
        directoryQueueChecked.removeAll()
    }

    func inspectDirectoryQueue(_ id: UUID, continuing: Bool = false) async {
        guard canCheckDirectoryQueue, let api, let store = directoryQueueStore,
              let queue = savedDirectoryQueues.first(where: { $0.id == id }),
              case let .terminal(saved) = queue.record.plan,
              directoryQueueChecking.insert(id).inserted else { return }
        defer { directoryQueueChecking.remove(id) }
        directoryQueueChecked.remove(id)
        directoryQueueErrors[id] = nil
        do {
            guard let verifyDirectoryQueueRoute, saved.hostKey == hostKey,
                  saved.routeDigest == directoryQueueRoute,
                  try await verifyDirectoryQueueRoute() == saved.routeDigest else { throw DirectoryQueueIssue.stale }

            var checkpoint = queue.progress
            var target = try directoryQueueTarget(saved, api: api)
            var liveReceipt = false
            for (index, step) in saved.steps.enumerated() where [.sent, .unknown].contains(checkpoint[index]) {
                if step.kind == .createDirectory {
                    guard try await target.entry(step.destination)?.isDirectory == true else {
                        throw DirectoryQueueIssue.uncertainDirectory
                    }
                    try await target.requireDirectory(step.destination)
                    checkpoint[index] = .succeeded
                    continue
                }
                let receipt = try await api.directoryReceipt(step.id)
                switch receipt?.status {
                case .succeeded: checkpoint[index] = .succeeded
                case .running, .active: liveReceipt = true
                case .paused, .failed: checkpoint[index] = .sent
                case .unknown, nil: checkpoint[index] = .unknown
                }
            }
            guard connected, sessionID == api.terminal, revision == api.revision,
                  store.saved.contains(where: { $0.id == id }) else { throw DirectoryQueueIssue.stale }
            try store.save(checkpoint)
            if liveReceipt {
                directoryQueueErrors[id] = L("仍有传输需要核对，请稍后重试。")
                return
            }
            let indices = saved.steps.indices.filter { checkpoint[$0] == .waiting || checkpoint[$0] == .sent }
            if indices.isEmpty {
                if checkpoint.unresolved == 0 { try store.discard(id) }
                else { directoryQueueErrors[id] = L("没有可继续的项目，请核对待确认的文件。") }
                return
            }
            try await verifyDirectoryQueuePaths(saved, progress: checkpoint, target: &target, api: api)
            guard canCheckDirectoryQueue, sessionID == api.terminal, revision == api.revision,
                  try await verifyDirectoryQueueRoute() == saved.routeDigest, canCheckDirectoryQueue,
                  sessionID == api.terminal else { throw DirectoryQueueIssue.stale }
            directoryQueueChecked.insert(id)
            if continuing && store.activate(id) {
                restoreDirectoryQueue(saved, progress: checkpoint, api: api)
            }
        } catch { directoryQueueErrors[id] = error.localizedDescription }
    }

    func discardDirectoryQueue(_ id: UUID) {
        guard !directoryQueueChecking.contains(id), savedDirectoryQueues.contains(where: { $0.id == id }) else { return }
        do {
            try directoryQueueStore?.discard(id)
            directoryQueueChecked.remove(id)
            directoryQueueErrors[id] = nil
        } catch { directoryQueueErrors[id] = error.localizedDescription }
    }

    private func directoryQueueTarget(_ saved: SavedTerminalDirectory,
                                      api: any TerminalFileTransport) throws -> DirectoryQueuePathInspection {
        let side = saved.direction.other
        let names = try side == .local ? DirectoryQueuePathInspection.localNames(saved.destination)
            : DirectoryTargetNames(local: false)
        return DirectoryQueuePathInspection(keys: names) { path in
            try await Self.list(side, path, api)
        }
    }

    private func verifyDirectoryQueuePaths(_ saved: SavedTerminalDirectory,
                                           progress: DirectoryQueueProgress,
                                           target: inout DirectoryQueuePathInspection,
                                           api: any TerminalFileTransport) async throws {
        var source = DirectoryQueuePathInspection { path in
            try await Self.list(saved.direction, path, api)
        }
        try await target.requireDirectory(saved.destination)
        var pendingDirectories = Set<Data>()
        for (index, step) in saved.steps.enumerated() {
            let state = progress[index]
            let parentPending = pendingDirectories.contains(Data(FilePath.parent(step.destination).utf8))
            switch (step.kind, state) {
            case (.file, .succeeded), (_, .unknown), (_, .cancelled): continue
            case (_, .succeeded), (.existingDirectory, _):
                try await target.requireDirectory(step.destination)
            case (.createDirectory, _):
                if !parentPending, try await target.entry(step.destination) != nil { throw DirectoryQueueIssue.stale }
                pendingDirectories.insert(Data(step.destination.utf8))
            case (.file, _):
                guard let actual = try await source.entry(step.source), actual.kind == .regular,
                      FileVersionHint(actual) == step.version else { throw DirectoryQueueIssue.stale }
                if parentPending { continue }
                let existing = try await target.entry(step.destination)
                if let hash = step.overwriteSHA256 {
                    guard existing?.kind == .regular else { throw DirectoryQueueIssue.stale }
                    let current: String?
                    if saved.direction.other == .local {
                        current = try await Task.detached { try DirectoryLocalFingerprint.read(step.destination) }.value
                    } else {
                        current = try await api.run(FileRequest(operation: .directoryFingerprint, path: step.destination)).sha256
                    }
                    guard current == hash else { throw DirectoryQueueIssue.stale }
                } else if existing != nil {
                    throw DirectoryQueueIssue.stale
                }
            }
        }
    }

    private func restoreDirectoryQueue(_ saved: SavedTerminalDirectory,
                                       progress: DirectoryQueueProgress, api: any TerminalFileTransport) {
        directoryCheckpoint = progress
        let files = saved.steps.enumerated().compactMap { index, step -> TransferFile? in
            guard step.kind == .file else { return nil }
            var file = TransferFile(id: step.id, direction: saved.direction, source: step.source,
                destination: step.destination, fileName: step.relativePath, resumeCapable: api.supportsResume,
                replace: step.overwriteSHA256 != nil, revision: api.revision, terminal: api.terminal,
                knownSize: step.version.size, sourceVersion: step.version, destinationVersion: step.targetVersion)
            switch progress[index] {
            case .succeeded: file.state = .done
            case .unknown: file.state = .unconfirmed
            case .sent: file.state = .resuming
            case .cancelled: file.state = .cancelled
            case .waiting: break
            }
            return file
        }
        task = TransferTask(id: progress.id, direction: saved.direction, host: saved.host,
            fileName: saved.name, destination: saved.destination, itemCount: saved.steps.count,
            files: files, directoryRemaining: saved.steps.count - progress.completed, directorySkipped: saved.skipped)
        directoryRun = DirectoryTransferRun(taskID: progress.id, direction: saved.direction,
            destination: saved.destination, steps: saved.steps, skipped: saved.skipped,
            hostKey: saved.hostKey, terminal: api.terminal)
        runDirectory(api, checking: false)
    }

    private func saveDirectoryProgress(_ change: (inout DirectoryQueueProgress) -> Void) throws {
        guard var checkpoint = directoryCheckpoint, let store = directoryQueueStore else { return }
        change(&checkpoint)
        try store.save(checkpoint)
        directoryCheckpoint = checkpoint
    }

    private func releaseDirectoryQueue() {
        detachDirectoryQueue = false
        guard let checkpoint = directoryCheckpoint else { return }
        directoryCheckpoint = nil
        directoryRun = nil
        directoryQueueStore?.release(checkpoint.id)
    }
}
