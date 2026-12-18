import Darwin
import Foundation
import Observation

enum FileSide: String, CaseIterable, Sendable {
    case local, remote
    var title: String { self == .local ? "本机" : "远端" }
    var other: FileSide { self == .local ? .remote : .local }
}

@MainActor @Observable
final class FileBrowser {
    var path: String
    var draft: String
    var selection = Set<Data>()
    var showHidden = false
    var filter = ""
    private(set) var entries: [FileEntry] = []
    private(set) var history: [String] = []
    private(set) var loading = false
    private(set) var error: String?
    /// A structured reason for the current error, so the view can tell a policy
    /// refusal from an I/O failure instead of matching on message text.
    private(set) var failure: DaemonError?
    private(set) var hasListing = false
    @ObservationIgnored private var reading: Task<Void, Never>?

    init(path: String) {
        self.path = path
        draft = path
    }

    var visible: [FileEntry] {
        entries.filter { entry in
            (showHidden || !entry.name.hasPrefix(".")) &&
            (filter.isEmpty || entry.name.localizedStandardContains(filter))
        }
    }

    var settled: Bool { hasListing && !loading && draft.utf8.elementsEqual(path.utf8) }

    var selected: [FileEntry] { visible.filter { selection.contains($0.id) } }

    func load(_ destination: String, back: Bool = false,
              using read: @escaping @MainActor (String) async throws -> FileListing) {
        reading?.cancel()
        loading = true
        error = nil
        failure = nil
        reading = Task { [weak self] in
            do {
                let listing = try await read(destination)
                guard let self, !Task.isCancelled else { return }
                if !listing.path.utf8.elementsEqual(path.utf8) {
                    if back { _ = history.popLast() }
                    else if hasListing { history.append(path) }
                    selection.removeAll()
                } else {
                    selection.formIntersection(listing.entries.map(\.id))
                }
                path = listing.path
                draft = listing.path
                entries = listing.entries
                hasListing = true
                loading = false
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.error = error.localizedDescription
                self.failure = error as? DaemonError
                loading = false
            }
        }
    }

    func cancelRead() {
        reading?.cancel()
        reading = nil
        loading = false
    }
}

struct FileTransferPlan: Sendable {
    let direction: FileSide
    let source: String
    let destination: String
    let entries: [FileEntry]
    let replacing: Set<Data>

    var label: String { direction == .local ? "上传" : "下载" }
}

/// The immutable facts about one transfer, frozen when it is started. A task
/// stays bound to the pane, connection and paths it began with, so switching
/// panes or tabs never redirects an in-flight copy.
struct TransferTask: Identifiable, Sendable {
    enum State: String, Sendable {
        case running, finished, failed, cancelled
    }

    let id: UUID
    let direction: FileSide
    let host: String
    let fileName: String
    let destination: String
    let itemCount: Int
    var state: State
    var bytes: UInt64?
    var total: UInt64?

    var label: String { direction == .local ? "上传" : "下载" }
    /// "上传 server.ts → api-dev" — the shape the footer and the menu show.
    var summary: String { "\(label) \(fileName) → \(host)" }
    var isRunning: Bool { state == .running }
}

@MainActor @Observable
final class TerminalFiles {
    let local = FileBrowser(path: ProcessInfo.processInfo.environment["HOME"]
                            ?? FileManager.default.homeDirectoryForCurrentUser.path)
    let remote = FileBrowser(path: ".")
    private(set) var connected = false
    private(set) var running = false
    private(set) var transferring = false
    private(set) var stopping = false
    private(set) var progress: FileProgress?
    private(set) var status: String?
    private(set) var failed = false
    /// The transfer this pane is running or last ran. Kept after completion so
    /// the summary can explain what happened, not just disappear.
    private(set) var task: TransferTask?
    @ObservationIgnored private var api: TerminalFileAPI?
    @ObservationIgnored private var transferID: UUID?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var rateWait: Task<Void, any Error>?
    @ObservationIgnored private var rateWaitDeadline: ContinuousClock.Instant?

    func bind(_ api: TerminalFileAPI) {
        self.api = api
        connected = true
    }

    func disconnect() {
        connected = false
        api = nil
        local.cancelRead()
        remote.cancelRead()
        rateWait?.cancel()
        // The daemon cancels unpublished transfers when the owning socket
        // closes. Keep the response task alive so it can report the outcome.
        if transferring { stopping = true }
    }

    func browser(_ side: FileSide) -> FileBrowser { side == .local ? local : remote }

    func loadInitial() {
        if !local.hasListing && !local.loading { navigate(.local, local.path) }
        if connected && !remote.hasListing && !remote.loading { navigate(.remote, remote.path) }
    }

    func navigate(_ side: FileSide, _ path: String, back: Bool = false) {
        guard side == .local || connected else { return }
        let api = self.api
        browser(side).load(path, back: back) { path in
            try await Self.list(side, path, api)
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
                self?.status = "已删除 \(count) 项"
            } catch {
                throw DaemonError(message: "已删除 \(count)/\(paths.count) 项。\(error.localizedDescription)")
            }
        }
    }

    func plan(_ side: FileSide, entries: [FileEntry]? = nil, source: String? = nil) throws -> FileTransferPlan {
        let selected = entries ?? browser(side).selected
        let target = browser(side.other)
        guard connected, browser(side).settled, target.settled, !selected.isEmpty else {
            throw DaemonError(message: "请先打开目标目录并选择源文件。")
        }
        guard selected.allSatisfy(\.transferable) else {
            throw DaemonError(message: "请选择普通文件或目录。符号链接与特殊文件不参与传输。")
        }
        var replacing = Set<Data>()
        for entry in selected {
            guard let existing = target.entries.first(where: { $0.id == entry.id }) else { continue }
            guard existing.kind == .regular, entry.kind == .regular else {
                throw DaemonError(message: "目标已有同名项目「\(entry.name)」。请先另选目录或更名。")
            }
            replacing.insert(entry.id)
        }
        return FileTransferPlan(direction: side, source: source ?? browser(side).path,
                                destination: target.path, entries: selected, replacing: replacing)
    }

    func report(_ error: any Error) {
        status = error.localizedDescription
        failed = true
        if task?.state == .running {
            task?.state = stopping ? .cancelled : .failed
        }
    }

    /// Drops a finished task from the summary. A running one is left alone:
    /// folding the strip must never cancel work.
    func dismissTask(_ id: UUID) {
        guard task?.id == id, task?.isRunning != true else { return }
        task = nil
    }

    func transfer(_ plan: FileTransferPlan, host: String) {
        guard let api, connected, !running else { return }
        transferring = true
        let taskID = UUID()
        let names = plan.entries.map(\.name)
        task = TransferTask(
            id: taskID, direction: plan.direction, host: host,
            fileName: names.count == 1 ? names[0] : "\(names[0]) 等 \(names.count) 项",
            destination: plan.destination, itemCount: plan.entries.count,
            state: .running, bytes: nil, total: nil
        )
        start { [weak self] in
            guard let self else { return }
            defer {
                transferring = false
                stopping = false
                progress = nil
                transferID = nil
                if task?.id == taskID, task?.state == .running { task?.state = .finished }
            }
            var count = 0
            do {
                for (offset, entry) in plan.entries.enumerated() {
                    try requireTransfer()
                    status = "\(plan.label) \(offset + 1)/\(plan.entries.count) · \(entry.name)"
                    let source = FilePath.join(plan.source, entry.name)
                    let destination = FilePath.join(plan.destination, entry.name)
                    if entry.isDirectory {
                        let items = try await directoryPlan(plan.direction, source, api: api)
                        for (index, item) in items.enumerated() {
                            try requireTransfer()
                            let from = item.relative.isEmpty ? source : FilePath.join(source, item.relative)
                            let to = item.relative.isEmpty ? destination : FilePath.join(destination, item.relative)
                            status = "\(plan.label) \(offset + 1)/\(plan.entries.count) · \(index + 1)/\(items.count) · \(item.relative.isEmpty ? entry.name : item.relative)"
                            try await transferStep {
                                if item.directory {
                                    try await Self.apply(plan.direction.other, FileRequest(operation: .mkdir, path: to), api)
                                } else {
                                    try await copy(plan.direction, source: from, destination: to, replace: false, api: api)
                                }
                            }
                        }
                    } else {
                        try await transferStep(allowsWait: plan.entries.count > 1) {
                            try await copy(plan.direction, source: source, destination: destination,
                                           replace: plan.replacing.contains(entry.id), api: api)
                        }
                    }
                    count += 1
                }
                status = "\(plan.label)完成 · \(count) 项"
            } catch {
                throw DaemonError(message: "\(plan.label)已完成 \(count)/\(plan.entries.count) 项。\(error.localizedDescription)")
            }
        }
    }

    func cancelTransfer() {
        guard transferring, !stopping else { return }
        stopping = true
        rateWait?.cancel()
        guard let api, let id = transferID else { return }
        Task {
            do {
                try await api.cancel(id)
            } catch let error as DaemonError where error.status == 404 {
                // The copy may finish before the cancellation reaches it, or
                // its POST may still be travelling. The request task reports
                // the result and polling tries once if it sees registration.
            } catch {
                report(error)
            }
        }
    }

    private func start(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !running else { return }
        running = true
        status = "正在处理…"
        failed = false
        work = Task { [weak self] in
            guard let self else { return }
            do { try await operation() }
            catch { report(error) }
            running = false
            navigate(.local, local.path)
            // Refreshing immediately after stopping a rate wait would spend
            // another request in the same full window.
            if connected && (rateWaitDeadline.map { $0 <= .now } ?? true) {
                navigate(.remote, remote.path)
            }
            work = nil
        }
    }

    private func requireTransfer() throws {
        guard connected else { throw Self.disconnected }
        if stopping { throw DaemonError(message: "传输已停止，已完成的项目保留。") }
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
                status = "执行限额 · 等待 \(seconds) 秒后继续 · \(step ?? "")"
                let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
                rateWaitDeadline = deadline
                let waiter = Task { try await ContinuousClock().sleep(until: deadline) }
                rateWait = waiter
                defer { rateWait = nil }
                do { try await waiter.value }
                catch {
                    try requireTransfer()
                    throw error
                }
                status = step
            }
        }
    }

    private func copy(_ side: FileSide, source: String, destination: String,
                      replace: Bool, api: TerminalFileAPI) async throws {
        let id = UUID()
        transferID = id
        progress = nil
        let poll = Task { [weak self] in
            var sentCancel = false
            while !Task.isCancelled {
                if let progress = try? await api.progress(id), let self, transferID == id, !Task.isCancelled {
                    self.progress = progress
                    if self.task?.state == .running {
                        self.task?.bytes = progress.bytes
                        self.task?.total = progress.total
                    }
                    if stopping && !sentCancel {
                        sentCancel = true
                        try? await api.cancel(id)
                    }
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        defer {
            poll.cancel()
            transferID = nil
            progress = nil
        }
        let upload = side == .local
        _ = try await api.run(FileRequest(operation: upload ? .upload : .download,
                                         path: upload ? destination : source,
                                         localPath: upload ? source : destination,
                                         transferId: id, replace: replace))
    }

    private struct CopyItem {
        let relative: String
        let directory: Bool
    }

    private func directoryPlan(_ side: FileSide, _ root: String, api: TerminalFileAPI) async throws -> [CopyItem] {
        var items = [CopyItem(relative: "", directory: true)]
        var directories = [(relative: "", depth: 0)]
        var index = 0
        while index < directories.count {
            try requireTransfer()
            let (relative, depth) = directories[index]
            index += 1
            guard depth < 64 else { throw DaemonError(message: "目录深度超过 64 层。") }
            let path = relative.isEmpty ? root : FilePath.join(root, relative)
            let listing = try await transferStep { try await Self.list(side, path, api) }
            for entry in listing.entries {
                guard entry.transferable else {
                    throw DaemonError(message: "目录包含符号链接或特殊文件「\(entry.name)」。")
                }
                let next = relative.isEmpty ? entry.name : FilePath.join(relative, entry.name)
                items.append(CopyItem(relative: next, directory: entry.isDirectory))
                if entry.isDirectory { directories.append((next, depth + 1)) }
                guard items.count <= 10_000 else { throw DaemonError(message: "单个目录最多传输 10,000 项。") }
            }
        }
        return items
    }

    private static var disconnected: DaemonError {
        DaemonError(message: "此终端已断开。请重新连接后核对文件。")
    }

    private static func list(_ side: FileSide, _ path: String, _ api: TerminalFileAPI?) async throws -> FileListing {
        let listing: FileListing
        if side == .remote {
            guard let api else { throw disconnected }
            listing = try await api.list(path)
        } else {
            listing = try await Task.detached { try LocalFiles.list(path) }.value
        }
        return FileListing(path: listing.path, entries: listing.entries.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            let order = $0.name.localizedStandardCompare($1.name)
            if order == .orderedSame { return $0.id.lexicographicallyPrecedes($1.id) }
            return order == .orderedAscending
        })
    }

    private static func apply(_ side: FileSide, _ request: FileRequest, _ api: TerminalFileAPI?) async throws {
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
        guard absolute.hasPrefix("/") else { throw DaemonError(message: "请输入本机绝对路径。") }
        let url = URL(fileURLWithPath: absolute, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        let entries = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(fields))
        return FileListing(path: url.path, entries: try entries.map(entry))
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
