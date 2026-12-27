import Foundation
import Observation

struct SavedManagedDirectory: Codable, Sendable {
    enum Endpoint: Codable, Sendable {
        case local
        case remote(host: String, routeDigest: String)

        init(_ endpoint: ManagedFileEndpoint) {
            if let route = endpoint.route {
                self = .remote(host: route.host.name, routeDigest: FileDraftRecord.routeSHA256(route))
            } else {
                self = .local
            }
        }

        var title: String {
            switch self {
            case .local: L("本机")
            case .remote(let host, _): host
            }
        }

        @MainActor func resolve(_ workspace: Workspace) throws -> ManagedFileEndpoint {
            switch self {
            case .local: return .local
            case let .remote(host, digest):
                guard let route = workspace.sharedHostRoute(host), FileDraftRecord.routeSHA256(route) == digest else {
                    throw DirectoryQueueIssue.stale
                }
                return .remote(route)
            }
        }
    }

    /// Stores the resolved request paths and filesystem conditions. The live
    /// route payload is reconstructed from the freshly verified configuration.
    struct File: Codable, Sendable {
        let id: UUID
        let host: String
        let operation: String
        let path: String
        let localPath: String?
        let destinationHost: String?
        let destinationPath: String?
        let replace: Bool
        let expectedDestination: ManagedTransferRequest.DestinationHint?
        let directoryCopy: DirectoryCopyCondition?
        let relativePath: String
        let size: UInt64?

        init(_ unit: ManagedFileUnit) {
            let request = unit.request
            id = unit.id
            host = request.host
            operation = request.operation
            path = request.path
            localPath = request.localPath
            destinationHost = request.destinationHost
            destinationPath = request.destinationPath
            replace = request.replace
            expectedDestination = request.expectedDestination
            directoryCopy = request.directoryCopy
            relativePath = unit.relativePath
            size = unit.size
        }

        var sourcePath: String { operation == "upload" ? (localPath ?? "") : path }
        var targetPath: String {
            switch operation {
            case "upload": path
            case "download": localPath ?? ""
            default: destinationPath ?? ""
            }
        }

        func unit(routes: [SharedHostRoute]) -> ManagedFileUnit {
            let request = ManagedTransferRequest(host: host, operation: operation, path: path,
                localPath: localPath, transferId: id, replace: replace, destinationHost: destinationHost,
                destinationPath: destinationPath,
                expectedRoutes: operation == "exchange" || directoryCopy != nil ? routes.map(RemoteEditorRoutePayload.init) : nil,
                expectedDestination: expectedDestination, directoryCopy: directoryCopy)
            return ManagedFileUnit(request: request, relativePath: relativePath, size: size)
        }
    }

    let source: Endpoint
    let destination: Endpoint
    let sourceDirectory: String
    let destinationDirectory: String
    let directories: [String]
    let files: [File]
    let concurrency: Int

    init(_ plan: ManagedFileBatchPlan, concurrency: Int) {
        source = Endpoint(plan.source)
        destination = Endpoint(plan.destination)
        sourceDirectory = plan.sourceDirectory
        destinationDirectory = plan.destinationDirectory
        directories = plan.directories
        files = plan.files.map(File.init)
        self.concurrency = max(1, min(3, concurrency))
    }

    @MainActor func resolve(id: UUID, workspace: Workspace, revision: UUID) throws -> ManagedFileBatchPlan {
        let from = try source.resolve(workspace)
        let to = try destination.resolve(workspace)
        let routes = ManagedFileCopyLocation.routes(from, to)
        return ManagedFileBatchPlan(id: id, source: from, sourceDirectory: sourceDirectory,
            destination: to, destinationDirectory: destinationDirectory, revision: revision,
            directories: directories, files: files.map { $0.unit(routes: routes) })
    }
}

struct SavedTerminalDirectory: Codable, Sendable {
    let host: String
    let routeDigest: String
    let hostKey: String
    let name: String
    let direction: FileSide
    let destination: String
    let steps: [DirectoryTransferStep]
    let skipped: Int
}

struct DirectoryQueueRecord: NativeRecoveryRecord {
    enum Plan: Codable, Sendable {
        case managed(SavedManagedDirectory)
        case terminal(SavedTerminalDirectory)

        var fileCount: Int {
            switch self {
            case .managed(let plan): plan.files.count
            case .terminal(let plan): plan.steps.count
            }
        }

        var directoryCount: Int {
            if case .managed(let plan) = self { return plan.directories.count }
            return 0
        }

        var destination: String {
            switch self {
            case .managed(let plan): plan.destinationDirectory
            case .terminal(let plan): plan.destination
            }
        }
    }

    let id: UUID
    let version = 1
    let service: String
    let updatedAt: Date
    let plan: Plan

    private enum CodingKeys: CodingKey { case id, service, updatedAt, plan, version }

    init(id: UUID, service: String, plan: Plan, updatedAt: Date = .now) {
        self.id = id
        self.service = service
        self.updatedAt = updatedAt
        self.plan = plan
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard try fields.decode(Int.self, forKey: .version) == version else {
            throw FileDraftRecoveryError.corrupt
        }
        id = try fields.decode(UUID.self, forKey: .id)
        service = try fields.decode(String.self, forKey: .service)
        updatedAt = try fields.decode(Date.self, forKey: .updatedAt)
        plan = try fields.decode(Plan.self, forKey: .plan)
    }

    func validated() throws -> Self {
        let count = plan.fileCount + plan.directoryCount
        guard count > 0, count <= 10_000, Self.isPath(plan.destination), service.utf8.count == 64 else {
            throw FileDraftRecoveryError.corrupt
        }
        switch plan {
        case .managed(let plan):
            guard Self.isPath(plan.sourceDirectory), (1...3).contains(plan.concurrency),
                  Set(plan.files.map(\.id)).count == plan.files.count,
                  plan.directories.allSatisfy(Self.isPath),
                  plan.files.allSatisfy({ Self.isPath($0.sourcePath) && Self.isPath($0.targetPath) }) else {
                throw FileDraftRecoveryError.corrupt
            }
        case .terminal(let plan):
            guard !plan.host.isEmpty, !plan.hostKey.isEmpty, plan.routeDigest.utf8.count == 64,
                  Set(plan.steps.map(\.id)).count == plan.steps.count,
                  plan.steps.allSatisfy({ Self.isPath($0.source) && Self.isPath($0.destination) }) else {
                throw FileDraftRecoveryError.corrupt
            }
        }
        return self
    }

    private static func isPath(_ value: String) -> Bool {
        value.hasPrefix("/") && !value.utf8.contains(0) &&
            value.split(separator: "/").allSatisfy { $0 != "." && $0 != ".." }
    }
}

struct DirectoryQueueProgress: NativeRecoveryRecord {
    enum State: UInt8, Sendable { case waiting, sent, succeeded, unknown, cancelled }

    let id: UUID
    var updatedAt = Date()
    private var rows: Data
    var directoriesCompleted = 0
    var directorySent = false
    var cancelled = false
    var paused = false
    var serviceInstance: String?

    init(_ record: DirectoryQueueRecord) {
        id = record.id
        rows = Data(repeating: State.waiting.rawValue, count: record.plan.fileCount)
    }

    subscript(index: Int) -> State {
        get { State(rawValue: rows[index]) ?? .unknown }
        set { rows[index] = newValue.rawValue }
    }

    var completed: Int { count(.succeeded) + directoriesCompleted }
    var waiting: Int { count(.waiting) }
    var unresolved: Int { count(.unknown) + count(.sent) + (directorySent ? 1 : 0) }

    private func count(_ state: State) -> Int { rows.count { $0 == state.rawValue } }

    func matches(_ record: DirectoryQueueRecord) -> Bool {
        id == record.id && rows.count == record.plan.fileCount &&
            directoriesCompleted <= record.plan.directoryCount &&
            (!directorySent || directoriesCompleted < record.plan.directoryCount)
    }

    func validated() throws -> Self {
        guard rows.count <= 10_000, rows.allSatisfy({ State(rawValue: $0) != nil }),
              (0...10_000).contains(directoriesCompleted) else { throw FileDraftRecoveryError.corrupt }
        return self
    }
}

enum DirectoryQueueIssue: LocalizedError {
    case stale, uncertainDirectory, storage

    var errorDescription: String? {
        switch self {
        case .stale: L("传输来源、路由或目标已变化，请重新预览。")
        case .uncertainDirectory: L("无法核实上次创建的目录，请先检查目标。")
        case .storage: L("无法保存目录队列。请检查存储后重试。")
        }
    }
}

struct SavedDirectoryQueue: Identifiable, Sendable {
    let record: DirectoryQueueRecord
    var progress: DirectoryQueueProgress
    var id: UUID { record.id }

    var needsAttention: Bool {
        progress.unresolved > 0 || (!progress.cancelled &&
            (progress.waiting > 0 || progress.directoriesCompleted < record.plan.directoryCount))
    }
}

@MainActor @Observable
final class DirectoryQueueRecovery {
    private(set) var saved: [SavedDirectoryQueue] = []
    private(set) var issue: String?
    @ObservationIgnored private var active: Set<UUID> = []
    @ObservationIgnored private var store: Store?
    @ObservationIgnored private(set) var profile: URL?

    private struct Store: Sendable {
        let service: String
        let plans: NativeRecoveryDisk<DirectoryQueueRecord>
        let progress: NativeRecoveryDisk<DirectoryQueueProgress>

        init(profile: URL, service: String) {
            self.service = service
            // Separate record types share the native stream-recovery key.
            let folder = "native-file-transfer-recovery"
            plans = NativeRecoveryDisk(profile: profile, folder: folder,
                maxEnvelope: 32 * 1024 * 1024, maxRecords: 64, suffix: ".queue-plan-v1")
            progress = NativeRecoveryDisk(profile: profile, folder: folder,
                maxEnvelope: 64 * 1024, maxRecords: 128, suffix: ".queue-progress-v1")
        }
    }

    func configure(profile: URL?, remoteKey: String?) {
        guard store == nil, let profile else { return }
        self.profile = profile.resolvingSymlinksInPath()
        let service = RemoteTextEncoding.sha256Hex(Data((remoteKey ?? "local").utf8))
        let store = Store(profile: profile, service: service)
        self.store = store
        reload()
    }

    func reload() {
        guard let store else { return }
        do {
            let plans = try store.plans.scan()
            let progress = try store.progress.scan()
            let checkpoints = Dictionary(uniqueKeysWithValues: progress.records.map { ($0.id, $0) })
            var damaged = plans.unreadable + progress.unreadable
            saved = plans.records.compactMap { record in
                guard record.service == store.service, !active.contains(record.id) else { return nil }
                guard let checkpoint = checkpoints[record.id], checkpoint.matches(record) else {
                    damaged += 1
                    return nil
                }
                let queue = SavedDirectoryQueue(record: record, progress: checkpoint)
                return queue.needsAttention ? queue : nil
            }
            issue = damaged == 0 ? nil : L("部分目录队列无法读取。")
        } catch {
            issue = error.localizedDescription
        }
    }

    func start(id: UUID, plan: DirectoryQueueRecord.Plan, serviceInstance: String?) throws -> DirectoryQueueProgress? {
        guard let store else { return nil }
        let record = DirectoryQueueRecord(id: id, service: store.service, plan: plan)
        var checkpoint = DirectoryQueueProgress(record)
        checkpoint.serviceInstance = serviceInstance
        guard !active.contains(id), !saved.contains(where: { $0.id == id }) else { throw DirectoryQueueIssue.storage }
        // No request can be sent until both records are durable.
        try store.progress.write(checkpoint)
        do { try store.plans.write(record) }
        catch {
            try? store.progress.remove(id)
            throw error
        }
        active.insert(id)
        return checkpoint
    }

    func activate(_ id: UUID) -> Bool {
        guard !active.contains(id), saved.contains(where: { $0.id == id }) else { return false }
        active.insert(id)
        saved.removeAll { $0.id == id }
        return true
    }

    func save(_ progress: DirectoryQueueProgress) throws {
        guard let store else { throw DirectoryQueueIssue.storage }
        var progress = progress
        progress.updatedAt = .now
        try store.progress.write(progress)
        if let index = saved.firstIndex(where: { $0.id == progress.id }) {
            saved[index].progress = progress
        }
    }

    func release(_ id: UUID) {
        guard active.remove(id) != nil else { return }
        reload()
    }

    func discard(_ id: UUID) throws {
        if let store {
            // Removing the plan first prevents a partial cleanup from making
            // already sent operations appear eligible for a retry.
            try store.plans.remove(id)
            try? store.progress.remove(id)
        }
        active.remove(id)
        saved.removeAll { $0.id == id }
    }
}

@MainActor
struct DirectoryQueuePathInspection {
    typealias List = @MainActor (String) async throws -> FileListing
    private let list: List
    private let keys: DirectoryTargetNames
    private var directories: [Data: [Data: FileEntry]] = [:]

    init(keys: DirectoryTargetNames = DirectoryTargetNames(local: false), list: @escaping List) {
        self.keys = keys
        self.list = list
    }

    mutating func requireDirectory(_ path: String) async throws {
        let key = Data(path.utf8)
        if directories[key] != nil { return }
        let listing = try await list(path)
        guard listing.path.utf8.elementsEqual(path.utf8) else { throw DirectoryQueueIssue.stale }
        directories[key] = Dictionary(listing.entries.map { (keys.key($0.name), $0) },
                                      uniquingKeysWith: { first, _ in first })
    }

    mutating func entry(_ path: String) async throws -> FileEntry? {
        let parent = FilePath.parent(path)
        try await requireDirectory(parent)
        return directories[Data(parent.utf8)]?[keys.key((path as NSString).lastPathComponent)]
    }

    static func localNames(_ path: String) throws -> DirectoryTargetNames {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        return DirectoryTargetNames(local: true, caseSensitive:
            try url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames ?? true)
    }
}
