import Foundation
import Observation

@MainActor @Observable
final class IndependentFilePaneModel {
    enum EndpointChoice: Hashable, Sendable {
        case local
        case host(String)
    }

    struct Binding: Equatable {
        let choice: EndpointChoice
        let workspace: UUID
        let revision: UUID?
        let service: String?
        let serviceBinding: String?
        let route: RemoteEditorRoutePayload?
        let available: Bool
    }

    struct Location: Equatable {
        let binding: Binding
        let directory: Data
        let navigation: UUID
    }

    struct PendingChange: Identifiable {
        enum Kind { case mkdir, rename, delete }
        let id = UUID()
        let kind: Kind
        let location: Location
        let directory: String
        let address: String
        let entries: [FileEntry]
        var initialName: String { kind == .rename ? entries.first?.name ?? "" : "" }
    }

    let workspace: Workspace
    private let initialLocalPath: String
    private(set) var choice: EndpointChoice = .local
    private(set) var browser: FileBrowser
    private(set) var busy = false
    private(set) var error: String?
    private(set) var receiptUnknown = false
    let preview = FilePreviewModel()
    private var applied: Binding?
    private var navigation = UUID()

    init(workspace: Workspace, localPath: String = FileManager.default.homeDirectoryForCurrentUser.path) {
        self.workspace = workspace
        initialLocalPath = localPath
        browser = FileBrowser(path: localPath)
    }

    var options: [EndpointChoice] {
        [.local] + workspace.hosts.compactMap { host in
            workspace.sharedHostRoute(host.name).map { _ in .host(host.name) }
        }
    }

    var endpoint: ManagedFileEndpoint? {
        switch choice {
        case .local: return .local
        case let .host(alias):
            // A remote Workspace refreshes its route snapshot along with its
            // observable host inventory, including changes to hops and proxies.
            guard workspace.hosts.contains(where: { $0.name == alias }) else { return nil }
            return workspace.sharedHostRoute(alias).map(ManagedFileEndpoint.remote)
        }
    }

    var binding: Binding {
        Binding(choice: choice, workspace: workspace.instanceToken, revision: workspace.hostRevision,
                service: workspace.remoteServiceName, serviceBinding: workspace.remoteFileServiceBinding,
                route: endpoint?.route.map(RemoteEditorRoutePayload.init),
                available: choice == .local || IndependentFileAPI.listingAvailable(workspace))
    }

    var address: String {
        if let route = endpoint?.route { return route.host.address }
        return choice == .local ? L("此 Mac") : L("主机已不可用")
    }

    var directory: String { browser.path }
    var selectedEntries: [FileEntry] { currentLocation == nil ? [] : browser.selected }
    var currentLocation: Location? {
        guard browser.settled, browser.error == nil, let applied, applied == binding else { return nil }
        return Location(binding: applied, directory: Data(directory.utf8), navigation: navigation)
    }

    var selectedDirectory: FileEntry? {
        selectedEntries.count == 1 && selectedEntries.first?.isDirectory == true ? selectedEntries.first : nil
    }

    var canChange: Bool {
        guard !busy, !receiptUnknown, currentLocation != nil else { return false }
        return choice == .local || (workspace.supportsShared(OrderedSFTPBatchModel.boundRoute)
                                    && workspace.supportsShared("sftp.batch.stop_on_error"))
    }

    var canMkdir: Bool {
        guard !busy, !receiptUnknown, currentLocation != nil else { return false }
        return choice == .local || workspace.supportsShared(workspace.remoteServiceName == nil
            ? "sftp.mkdir_exclusive" : ManagedFilePlanner.remoteTreeCapability)
    }

    var canPreviewFile: Bool {
        currentLocation != nil && browser.selectedFile != nil
            && (choice == .local || workspace.supportsShared("sftp.content.bound_route"))
    }

    func select(_ choice: EndpointChoice) {
        guard !busy else { return }
        self.choice = choice
        synchronize()
    }

    /// View observation and explicit operations both take this path. Keep pane
    /// preferences while dropping every row and confirmation from the old route.
    func synchronize() {
        let current = binding
        guard applied != current else { return }
        let previous = browser
        previous.cancelRead()
        preview.close()
        let path = choice == .local ? initialLocalPath : "."
        browser = FileBrowser(path: path)
        browser.sort = previous.sort
        browser.filter = previous.filter
        browser.showHidden = previous.showHidden
        applied = current
        error = nil
        receiptUnknown = false
        load(path)
    }

    func navigate(to path: String) {
        guard !busy, applied == binding, !path.isEmpty, !path.utf8.contains(0) else { return }
        let destination = if choice == .local || path.hasPrefix("/") || !browser.hasListing {
            path
        } else {
            FilePath.join(directory, path)
        }
        load(destination)
    }

    func open(_ entry: FileEntry) {
        guard entry.isDirectory, currentLocation != nil, browser.visible.contains(where: { $0.id == entry.id }) else {
            return
        }
        navigate(to: FilePath.join(directory, entry.name))
    }

    func back() {
        guard !busy, applied == binding, let previous = browser.history.last else { return }
        load(previous, back: true)
    }

    func up() {
        guard browser.hasListing, directory != "/" else { return }
        navigate(to: FilePath.parent(directory))
    }

    func refresh() {
        guard !busy else { return }
        guard applied == binding else { synchronize(); return }
        receiptUnknown = false
        load(directory)
    }

    private func load(_ path: String, back: Bool = false, preservingError: Bool = false) {
        guard let target = applied, target == binding, target.available, let endpoint else {
            error = IndependentFileAPI.unavailable.localizedDescription
            return
        }
        if !preservingError { error = nil }
        navigation = UUID()
        preview.close()
        browser.load(path, back: back) { [self] path in
            let listing = try await IndependentFileAPI.list(workspace: workspace, endpoint: endpoint,
                                                            path: path, revision: target.revision)
            guard binding == target else { throw Self.stale }
            return listing
        }
    }

    func dismiss() {
        browser.cancelRead()
        preview.close()
        applied = nil
    }

    func openPreview() {
        guard canPreviewFile, let entry = browser.selectedFile, let location = currentLocation, let endpoint else {
            return
        }
        let path = FilePath.join(directory, entry.name)
        let revision = location.binding.revision
        let request = FilePreviewRequest(id: UUID(), side: endpoint.route == nil ? .local : .remote,
            path: path, name: entry.name, listedSize: entry.size, listedModified: entry.modifiedUnix,
            revision: revision ?? location.binding.workspace, terminal: nil)
        preview.present(request) { [self] in
            let content = try await IndependentFileAPI.preview(workspace: workspace, endpoint: endpoint,
                                                                path: path, revision: revision, size: entry.size)
            guard currentLocation == location else { throw Self.stale }
            return content
        }
    }

    func prepareChange(_ kind: PendingChange.Kind) -> PendingChange? {
        guard let location = currentLocation else { return nil }
        let entries = selectedEntries
        switch kind {
        case .mkdir: guard canMkdir else { return nil }
        case .rename: guard canChange, entries.count == 1 else { return nil }
        case .delete:
            guard canChange, !entries.isEmpty, entries.count <= OrderedSFTPRequest.itemLimit else { return nil }
        }
        return PendingChange(kind: kind, location: location, directory: directory, address: address,
                             entries: kind == .mkdir ? [] : entries)
    }

    func perform(_ change: PendingChange, name: String = "") async {
        guard !busy else { return }
        error = nil
        do {
            guard let endpoint, isCurrent(change), change.kind == .mkdir ? canMkdir : canChange else {
                throw Self.stale
            }
            if change.kind != .delete {
                guard FilePath.validName(name) else { throw DaemonError(message: L("请输入有效的文件名。")) }
                if change.kind == .rename, change.entries.first?.id == Data(name.utf8) { return }
            }
            busy = true
            defer { busy = false }
            let revision = change.location.binding.revision
            let latest = try await IndependentFileAPI.list(workspace: workspace, endpoint: endpoint,
                                                           path: change.directory, revision: revision)
            guard isCurrent(change) else { throw Self.stale }
            let latestByID = Dictionary(latest.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            guard latest.path.utf8.elementsEqual(change.directory.utf8),
                  change.entries.allSatisfy({ entry in latestByID[entry.id].map { Self.sameVersion($0, entry) } == true })
            else { throw IndependentFileAPI.directoryChanged }
            try Task.checkCancellation()
            switch change.kind {
            case .mkdir:
                try await IndependentFileAPI.mkdir(workspace: workspace, endpoint: endpoint,
                    path: FilePath.join(change.directory, name), revision: revision)
            case .rename, .delete:
                let requests = change.entries.map { entry in
                    FileRequest(operation: change.kind == .rename ? .rename : .remove,
                        path: FilePath.join(change.directory, entry.name),
                        to: change.kind == .rename ? FilePath.join(change.directory, name) : nil,
                        directory: entry.isDirectory)
                }
                try await IndependentFileAPI.change(workspace: workspace, endpoint: endpoint,
                                                    revision: revision, changes: requests)
            }
            if currentLocation == change.location { load(change.directory) }
        } catch {
            self.error = (error as? DaemonError)?.policyExplanation ?? error.localizedDescription
            receiptUnknown = (error as? DaemonError)?.kind == .resultUnknown
            // Earlier items of a multi-delete may already have succeeded.
            if !receiptUnknown, currentLocation == change.location, change.kind == .delete {
                load(change.directory, preservingError: true)
            }
        }
    }

    private func isCurrent(_ change: PendingChange) -> Bool {
        currentLocation == change.location
            && (change.kind == .mkdir || selectedEntries.map(\.id) == change.entries.map(\.id))
    }

    private static func sameVersion(_ actual: FileEntry, _ original: FileEntry) -> Bool {
        actual.id == original.id && actual.kind == original.kind
            && actual.size == original.size && actual.modifiedUnix == original.modifiedUnix
    }

    func transferSource(entries: [FileEntry]? = nil) -> ManagedFileBatchSource? {
        guard let location = currentLocation, let endpoint, let revision = location.binding.revision else { return nil }
        let wanted = entries ?? selectedEntries
        guard !wanted.isEmpty, wanted.allSatisfy(\.transferable) else { return nil }
        let available = Dictionary(browser.visible.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard wanted.allSatisfy({ original in available[original.id].map { Self.sameVersion($0, original) } == true })
        else { return nil }
        return ManagedFileBatchSource(endpoint: endpoint, directory: directory, entries: wanted, revision: revision)
    }

    func canPreviewTransfer(to other: IndependentFilePaneModel) -> Bool {
        guard !busy, !other.busy, workspace === other.workspace, let source = transferSource(),
              let target = other.endpoint, other.currentLocation != nil else { return false }
        return source.endpoint.route != nil || target.route != nil
    }

    func previewTransfer(to other: IndependentFilePaneModel, entries: [FileEntry]? = nil) async {
        guard !busy, !other.busy, workspace === other.workspace, let origin = currentLocation,
              let target = other.currentLocation, let destination = other.endpoint,
              let source = transferSource(entries: entries) else { return }
        error = nil
        if workspace.remoteServiceName != nil, source.endpoint.route == nil || destination.route == nil {
            do {
                try workspace.fileBrowser.preview(workspace: workspace, source: source,
                    destination: destination, path: other.directory) { [weak self, weak other] in
                        if self?.currentLocation == origin { self?.refresh() }
                        if other?.currentLocation == target { other?.refresh() }
                    }
            } catch { self.error = error.localizedDescription }
            return
        }
        busy = true
        defer { busy = false }
        do {
            let plan = try await ManagedFilePlanner.build(workspace: workspace, source: source,
                                                          destination: destination, destinationPath: other.directory)
            guard currentLocation == origin, other.currentLocation == target,
                  let current = transferSource(entries: entries),
                  current.entries.map(\.id) == source.entries.map(\.id) else { throw Self.stale }
            workspace.sharedFiles.openTransferBatch(workspace: workspace, plan: plan)
        } catch {
            self.error = (error as? DaemonError)?.policyExplanation ?? error.localizedDescription
        }
    }

    private static var stale: DaemonError {
        DaemonError(message: L("文件端点、目录或选区已变化，请重新选择。"), code: "route_changed")
    }
}
