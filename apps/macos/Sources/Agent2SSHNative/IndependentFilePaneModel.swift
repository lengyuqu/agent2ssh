import Foundation
import Observation

/// A host picked in one service is meaningful only with the route shown there.
struct IndependentFileHostTarget: Equatable {
    let alias: String
    private let workspaceID: UUID
    private let revision: UUID?
    private let serviceBinding: String?
    private let route: RemoteEditorRoutePayload?

    @MainActor
    init(workspace: Workspace, alias: String, matching displayedHost: Host? = nil) {
        self.alias = alias
        workspaceID = workspace.instanceToken
        revision = workspace.hostRevision
        serviceBinding = workspace.remoteFileServiceBinding
        if let current = workspace.sharedHostRoute(alias),
           displayedHost.map({ !current.host.changesConnection(from: $0) }) ?? true {
            route = RemoteEditorRoutePayload(route: current)
        } else {
            route = nil
        }
    }

    @MainActor
    static func selected(in workspace: Workspace) -> Self? {
        workspace.selected.map { Self(workspace: workspace, alias: $0) }
    }

    @MainActor
    func resolve(in workspace: Workspace) -> SharedHostRoute? {
        guard workspaceID == workspace.instanceToken, revision == workspace.hostRevision,
              serviceBinding == workspace.remoteFileServiceBinding, let route,
              workspace.hosts.contains(where: { $0.name == alias }),
              let current = workspace.sharedHostRoute(alias), RemoteEditorRoutePayload(route: current) == route
        else { return nil }
        return current
    }

    var unavailableMessage: String {
        L("文件主机「\(alias)」已删除或连接配置已变化，请重新选择。")
    }
}

@MainActor @Observable
final class IndependentFilePaneModel {
    enum EndpointChoice: Hashable, Sendable {
        case local
        case host(String)
    }

    enum TypeFilter: String, CaseIterable {
        case all, directories, files

        var title: String {
            switch self {
            case .all: L("全部")
            case .directories: L("目录")
            case .files: L("文件")
            }
        }

        func includes(_ entry: FileEntry) -> Bool {
            switch self {
            case .all: true
            case .directories: entry.isDirectory
            case .files: !entry.isDirectory
            }
        }
    }

    enum EmptyListing: Equatable {
        case directory, filtered
    }

    struct Binding: Equatable {
        let choice: EndpointChoice
        let workspace: UUID
        let revision: UUID?
        let service: String?
        let serviceBinding: String?
        let route: RemoteEditorRoutePayload?
        let available: Bool

        func matchesEndpoint(_ other: Self) -> Bool {
            choice == other.choice && workspace == other.workspace && revision == other.revision
                && service == other.service && serviceBinding == other.serviceBinding && route == other.route
        }
    }

    struct Location: Equatable {
        let binding: Binding
        let directory: Data
        let navigation: UUID
    }

    enum LocationIssue: Equatable {
        case endpoint, loading, draft, failure(String), noListing

        var message: String {
            switch self {
            case .endpoint: L("文件端点不可用")
            case .loading: L("正在读取目录…")
            case .draft: L("请提交路径或返回已加载目录")
            case let .failure(message): message
            case .noListing: L("尚未加载")
            }
        }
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

    struct DirectoryFailure {
        let id = UUID()
        let input: String
        let message: String
        let detail: String

        init(input: String, error: any Error) {
            self.input = input
            message = Self.message(for: error)
            // These directory requests only read. Keep the server evidence without
            // the mutation client's generic advice about an unknown write outcome.
            if var daemon = error as? DaemonError {
                if daemon.kind == .resultUnknown { daemon.kind = .diagnostic }
                detail = [daemon.policyExplanation, daemon.localizedDescription].compactMap { $0 }.joined(separator: "\n\n")
            } else {
                detail = error.localizedDescription
            }
        }

        private static func message(for error: any Error) -> String {
            switch (error as? POSIXError)?.code {
            case .ENOENT: return L("目录不存在")
            case .ENOTDIR: return L("此路径不是目录")
            case .EACCES, .EPERM: return L("无权访问此目录")
            default: break
            }
            switch (error as? CocoaError)?.code {
            case .fileNoSuchFile, .fileReadNoSuchFile: return L("目录不存在")
            case .fileReadNoPermission: return L("无权访问此目录")
            default: break
            }
            switch (error as? URLError)?.code {
            case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .networkConnectionLost,
                 .notConnectedToInternet, .timedOut:
                return L("目录连接中断")
            default: break
            }
            guard let daemon = error as? DaemonError else { return L("无法读取目录") }
            if daemon.isPolicyRefusal { return L("无权访问此目录") }
            switch daemon.code {
            case "sftp_not_found": return L("目录不存在")
            case "sftp_not_directory": return L("此路径不是目录")
            case "sftp_permission_denied": return L("无权访问此目录")
            case "sftp_connection_lost", "ssh_connect_failed", "remote_unavailable", "timeout":
                return L("目录连接中断")
            case "invalid_directory_path": return L("请输入有效的目录路径")
            case "local_absolute_path_required": return L("请输入本机绝对路径。")
            default: break
            }
            let reason = daemon.message.lowercased()
            // Older listing handlers wrap an SFTP status in a generic HTTP 400.
            let status = reason.components(separatedBy: "sftp status ").dropFirst().last?
                .prefix(while: \.isNumber)
            switch status {
            case "2": return L("目录不存在")
            case "3": return L("无权访问此目录")
            case "6", "7": return L("目录连接中断")
            default: break
            }
            if reason.contains("not a directory") { return L("此路径不是目录") }
            if daemon.status == 403 { return L("无权访问此目录") }
            if reason.contains("connection lost") || reason.contains("connection was lost")
                || reason.contains("connection closed") || reason.contains("connection reset")
                || reason.contains("connection refused")
                || reason.contains("channel closed") || reason.contains("network is unreachable")
                || reason.contains("offline") || reason.contains("timed out") {
                return L("目录连接中断")
            }
            return L("无法读取目录")
        }
    }

    typealias DirectoryReader = @MainActor (Workspace, ManagedFileEndpoint, String, UUID?) async throws -> FileListing

    let id = UUID()
    let workspace: Workspace
    private let initialLocalPath: String
    private(set) var choice: EndpointChoice = .local
    private(set) var hostTarget: IndependentFileHostTarget?
    private(set) var browser: FileBrowser
    private(set) var busy = false
    var typeFilter: TypeFilter = .all {
        didSet {
            guard oldValue != typeFilter else { return }
            transferRevision = UUID()
            browser.selection.formIntersection(visibleEntries.map(\.id))
        }
    }
    private(set) var transferRevision = UUID()
    private(set) var appendedFiles: [DirectoryTransferRoot] = []
    private(set) var appendedRevision = UUID()
    private(set) var error: String?
    private(set) var directoryFailure: DirectoryFailure?
    private(set) var receiptUnknown = false
    let preview = FilePreviewModel()
    let permissions = IndependentFilePermissions()
    private var applied: Binding?
    private var navigation = UUID()
    private var requestedPath: String?
    @ObservationIgnored private let readDirectory: DirectoryReader

    init(workspace: Workspace, localPath: String = FileManager.default.homeDirectoryForCurrentUser.path,
         host: IndependentFileHostTarget? = nil,
         readDirectory: @escaping DirectoryReader = IndependentFileAPI.list(workspace:endpoint:path:revision:)) {
        self.workspace = workspace
        initialLocalPath = localPath
        hostTarget = host
        choice = host.map { .host($0.alias) } ?? .local
        browser = FileBrowser(path: host == nil ? localPath : ".")
        self.readDirectory = readDirectory
    }

    var options: [EndpointChoice] {
        [.local] + workspace.hosts.compactMap { host in
            workspace.sharedHostRoute(host.name).map { _ in .host(host.name) }
        }
    }

    var endpoint: ManagedFileEndpoint? {
        switch choice {
        case .local: return .local
        case .host: return hostTarget?.resolve(in: workspace).map(ManagedFileEndpoint.remote)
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

    var endpointTitle: String {
        if let route = endpoint?.route { return route.host.name + " · " + route.host.address }
        if case let .host(alias) = choice { return alias + " · " + L("主机已不可用") }
        return L("此 Mac")
    }

    var directory: String { browser.path }

    var listedLocation: Location? {
        guard let applied, applied == binding, applied.available, browser.hasListing else { return nil }
        return Location(binding: applied, directory: Data(directory.utf8), navigation: navigation)
    }

    var locationIssue: LocationIssue? {
        let current = binding
        guard current.available, endpoint != nil else { return .endpoint }
        guard applied == current else { return .noListing }
        if browser.loading { return .loading }
        if let failure = directoryFailure { return .failure(failure.message) }
        if browser.error != nil { return .failure(L("无法读取目录")) }
        guard browser.hasListing else { return .noListing }
        if !browser.draft.utf8.elementsEqual(directory.utf8) { return .draft }
        return nil
    }

    var visibleEntries: [FileEntry] { browser.visible.filter(typeFilter.includes) }
    var emptyListing: EmptyListing? {
        guard currentLocation != nil, visibleEntries.isEmpty else { return nil }
        return browser.entries.isEmpty ? .directory : .filtered
    }

    var canClearFilters: Bool {
        !browser.filter.isEmpty || typeFilter != .all
            || (!browser.showHidden && browser.entries.contains(where: { $0.name.hasPrefix(".") }))
    }

    func clearFilters() {
        // Keep the visible selection; a row hidden by the old filter must not
        // become a target for a file operation as a side effect of clearing it.
        browser.selection.formIntersection(visibleEntries.map(\.id))
        setFilter("")
        setShowHidden(true)
        typeFilter = .all
    }

    func setFilter(_ value: String) {
        guard !browser.filter.utf8.elementsEqual(value.utf8) else { return }
        transferRevision = UUID()
        browser.filter = value
        browser.selection.formIntersection(visibleEntries.map(\.id))
    }

    func setShowHidden(_ value: Bool) {
        guard browser.showHidden != value else { return }
        transferRevision = UUID()
        browser.showHidden = value
        browser.selection.formIntersection(visibleEntries.map(\.id))
    }

    func setSort(_ value: FileSort) {
        guard browser.sort != value else { return }
        transferRevision = UUID()
        browser.sort = value
    }

    func setDraft(_ value: String) {
        guard !browser.draft.utf8.elementsEqual(value.utf8) else { return }
        transferRevision = UUID()
        browser.draft = value
    }

    var selectedEntries: [FileEntry] {
        currentLocation == nil ? [] : visibleEntries.filter { browser.selection.contains($0.id) }
    }
    var selectedFile: FileEntry? {
        let selected = selectedEntries
        return selected.count == 1 && selected.first?.kind == .regular ? selected.first : nil
    }
    var currentLocation: Location? {
        guard locationIssue == nil, let applied else { return nil }
        return Location(binding: applied, directory: Data(directory.utf8), navigation: navigation)
    }

    var canReturnToListedDirectory: Bool {
        !busy && browser.hasListing && applied == binding && (directoryFailure != nil
            || !browser.draft.utf8.elementsEqual(directory.utf8))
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
        selectedFile != nil
            && (choice == .local || workspace.supportsShared("sftp.content.bound_route"))
    }

    var canEdit: Bool {
        guard !busy, selectedFile != nil, !workspace.fileBrowser.openingEditor else { return false }
        if choice == .local { return true }
        return workspace.available && workspace.remoteEditors.supportsBoundEditing(workspace)
            && (workspace.remoteServiceName == nil || workspace.supportsShared("sftp.browser.attach"))
    }

    var permissionTarget: IndependentFilePermissions.Target? {
        guard !busy, let location = currentLocation, let route = endpoint?.route,
              let revision = location.binding.revision, IndependentFileAPI.browserPermissionsAvailable(workspace)
        else { return nil }
        let entries = selectedEntries
        guard !entries.isEmpty, entries.count <= 20 else { return nil }
        return .init(location: location, route: route, revision: revision,
                     paths: entries.map { FilePath.join(directory, $0.name) })
    }

    func openEditor() async {
        guard canEdit, let selected = selectedFile, let location = currentLocation, let endpoint else { return }
        error = nil
        do {
            try await workspace.fileBrowser.edit(workspace: workspace, pane: self, location: location,
                                                endpoint: endpoint, entry: selected)
        } catch {
            if currentLocation == location, !(error is CancellationError) {
                self.error = (error as? DaemonError)?.policyExplanation ?? error.localizedDescription
            }
        }
    }

    func select(_ choice: EndpointChoice) {
        switch choice {
        case .local: selectLocal()
        case let .host(alias): selectHost(IndependentFileHostTarget(workspace: workspace, alias: alias))
        }
    }

    func selectLocal() {
        guard !busy else { return }
        choice = .local
        hostTarget = nil
        synchronize()
    }

    func selectHost(_ target: IndependentFileHostTarget) {
        guard !busy, target.resolve(in: workspace) != nil else { return }
        choice = .host(target.alias)
        hostTarget = target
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
        permissions.close()
        workspace.fileBrowser.invalidateEditorLink(paneID: id)
        if let applied, applied.matchesEndpoint(current), previous.hasListing {
            self.applied = current
            navigation = UUID()
            if !current.available, directoryFailure == nil {
                directoryFailure = DirectoryFailure(input: requestedPath ?? previous.draft,
                    error: URLError(.networkConnectionLost))
            }
            requestedPath = nil
            return
        }
        clearAppendedFiles()
        let path = choice == .local ? initialLocalPath : "."
        browser = FileBrowser(path: path)
        browser.sort = previous.sort
        browser.filter = previous.filter
        browser.showHidden = previous.showHidden
        applied = current
        error = nil
        directoryFailure = nil
        receiptUnknown = false
        load(path)
    }

    enum SwapIssue {
        case busy
        case left(LocationIssue)
        case right(LocationIssue)

        var message: String {
            switch self {
            case .busy: L("正在处理…")
            case let .left(issue): L("左栏：\(issue.message)")
            case let .right(issue): L("右栏：\(issue.message)")
            }
        }
    }

    func swapIssue(with other: IndependentFilePaneModel) -> SwapIssue? {
        if busy || other.busy { return .busy }
        if let issue = locationIssue { return .left(issue) }
        if let issue = other.locationIssue { return .right(issue) }
        return nil
    }

    @discardableResult
    func swapEndpoints(with other: IndependentFilePaneModel) -> Bool {
        guard self !== other, workspace === other.workspace, swapIssue(with: other) == nil else { return false }
        let original = BrowsingState(self)
        adopt(BrowsingState(other))
        other.adopt(original)
        return true
    }

    private struct BrowsingState {
        let choice: EndpointChoice
        let host: IndependentFileHostTarget?
        let browser: FileBrowser
        let typeFilter: TypeFilter
        let appended: [DirectoryTransferRoot]
        let error: String?
        let receiptUnknown: Bool

        @MainActor
        init(_ pane: IndependentFilePaneModel) {
            choice = pane.choice
            host = pane.hostTarget
            browser = pane.browser
            typeFilter = pane.typeFilter
            appended = pane.appendedFiles
            error = pane.error
            receiptUnknown = pane.receiptUnknown
        }
    }

    private func adopt(_ state: BrowsingState) {
        preview.close()
        permissions.close()
        workspace.fileBrowser.invalidateEditorLink(paneID: id)
        choice = state.choice
        hostTarget = state.host
        browser = state.browser
        typeFilter = state.typeFilter
        appendedFiles = state.appended
        appendedRevision = UUID()
        error = state.error
        receiptUnknown = state.receiptUnknown
        applied = binding
        navigation = UUID()
        requestedPath = nil
        transferRevision = UUID()
    }

    func navigate(to path: String) {
        guard !busy, applied == binding else { return }
        let destination = if choice == .local || path.hasPrefix("/") || !browser.hasListing {
            path
        } else {
            FilePath.join(directory, path)
        }
        load(destination, input: path)
    }

    func open(_ entry: FileEntry) {
        guard entry.isDirectory, currentLocation != nil, visibleEntries.contains(where: { $0.id == entry.id }) else {
            return
        }
        navigate(to: FilePath.join(directory, entry.name))
    }

    func back() {
        if canReturnToListedDirectory { returnToListedDirectory(); return }
        guard !busy, applied == binding, let previous = browser.history.last else { return }
        load(previous, direction: .back)
    }

    func forward() {
        guard !busy, applied == binding, let next = browser.forwardHistory.last else { return }
        load(next, direction: .forward)
    }

    func returnToListedDirectory() {
        guard canReturnToListedDirectory else { return }
        load(directory, direction: .refresh)
    }

    func up() {
        guard browser.hasListing, directory != "/" else { return }
        navigate(to: FilePath.parent(directory))
    }

    func refresh() {
        guard !busy else { return }
        guard applied == binding else { synchronize(); return }
        receiptUnknown = false
        load(directory, direction: .refresh)
    }

    private func load(_ path: String, input: String? = nil, direction: FileBrowser.Navigation = .visit,
                      preservingError: Bool = false) {
        guard let target = applied, target == binding else { return }
        // An unavailable host is a selection problem, not a failed path
        // request. Preserve the specific reason even before the first listing.
        guard let endpoint else {
            error = hostTarget?.unavailableMessage ?? IndependentFileAPI.unavailable.localizedDescription
            return
        }
        guard target.available || browser.hasListing else {
            error = IndependentFileAPI.unavailable.localizedDescription
            return
        }
        let input = input ?? path
        if !preservingError { error = nil }
        directoryFailure = nil
        navigation = UUID()
        preview.close()
        let request = navigation
        let browser = browser
        browser.draft = input
        requestedPath = input
        browser.load(path, navigation: direction, preservingDraftEdits: true, onFailure: { [weak self] error in
            guard let self, applied == target, binding == target, navigation == request else { return }
            requestedPath = nil
            directoryFailure = DirectoryFailure(input: input, error: error)
        }) { [self] path in
            guard !input.isEmpty, !input.utf8.contains(0) else {
                throw DaemonError(message: L("请输入有效的目录路径"), code: "invalid_directory_path")
            }
            guard target.available else {
                if !workspace.available { throw URLError(.networkConnectionLost) }
                throw IndependentFileAPI.unavailable
            }
            let listing = try await readDirectory(workspace, endpoint, path, target.revision)
            guard !Task.isCancelled, binding == target, applied == target, navigation == request else { throw Self.stale }
            requestedPath = nil
            return listing
        }
    }

    func dismiss() {
        browser.cancelRead()
        preview.close()
        permissions.close()
        workspace.fileBrowser.invalidateEditorLink(paneID: id)
        applied = nil
        requestedPath = nil
    }

    func openPreview() {
        guard canPreviewFile, let entry = selectedFile, let location = currentLocation, let endpoint else {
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

    func chooseLocalDirectory(_ url: URL, at location: Location) {
        guard !busy, choice == .local, currentLocation == location, url.isFileURL else { return }
        navigate(to: url.path)
    }

    func chooseRemoteDirectory(_ path: String, at location: Location) {
        guard currentLocation == location, endpoint?.route != nil else { return }
        navigate(to: path)
    }

    func appendLocalFiles(_ urls: [URL], at location: Location) async {
        guard !busy, choice == .local, currentLocation == location, !urls.isEmpty else { return }
        error = nil
        do {
            let files = try await IndependentFileAPI.localFileRoots(urls)
            guard !Task.isCancelled, !busy, choice == .local, currentLocation == location else { return }
            var seen = Set(appendedFiles.map(\.id))
            appendedFiles += files.filter { seen.insert($0.id).inserted }
            appendedRevision = UUID()
        } catch {
            if currentLocation == location { self.error = error.localizedDescription }
        }
    }

    func removeAppendedFile(_ id: Data) {
        appendedFiles.removeAll { $0.id == id }
        appendedRevision = UUID()
    }

    private func clearAppendedFiles() {
        appendedFiles.removeAll()
        appendedRevision = UUID()
    }

    func transferSource(entries: [FileEntry]? = nil, includingAppended: Bool = false) -> ManagedFileBatchSource? {
        guard let location = currentLocation, let endpoint, let revision = location.binding.revision else { return nil }
        let wanted = entries ?? selectedEntries
        guard wanted.allSatisfy(\.transferable) else { return nil }
        let available = Dictionary(visibleEntries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard wanted.allSatisfy({ original in available[original.id].map { Self.sameVersion($0, original) } == true })
        else { return nil }
        if choice == .local, includingAppended, !appendedFiles.isEmpty {
            var ids = Set<Data>()
            let regularRoots = wanted.map { DirectoryTransferRoot(directory: directory, entry: $0) }
            let roots = (regularRoots + appendedFiles).filter { ids.insert($0.id).inserted }
            return ManagedFileBatchSource(endpoint: endpoint, directory: directory, entries: roots.map(\.entry),
                                          revision: revision, sourceRoots: roots)
        }
        guard !wanted.isEmpty else { return nil }
        return ManagedFileBatchSource(endpoint: endpoint, directory: directory, entries: wanted, revision: revision)
    }

    func canPreviewTransfer(to other: IndependentFilePaneModel) -> Bool {
        IndependentFileTransferIntent(from: self, to: other, includingAppended: true) != nil
    }

    func previewTransfer(to other: IndependentFilePaneModel, entries: [FileEntry]? = nil,
                         intent: IndependentFileTransferIntent? = nil) async {
        guard !busy, !other.busy, let frozen = intent ?? IndependentFileTransferIntent(
            from: self, to: other, entries: entries) else { return }
        guard frozen.isCurrent(from: self, to: other) else {
            error = Self.stale.localizedDescription
            return
        }
        let source = frozen.source
        let destination = frozen.destination
        error = nil
        if workspace.remoteServiceName != nil, source.endpoint.route == nil || destination.route == nil {
            let origin = currentLocation, target = other.currentLocation
            do {
                try workspace.fileBrowser.preview(workspace: workspace, source: source,
                    destination: destination, path: frozen.destinationDirectory) { [weak self, weak other] in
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
                                                          destination: destination, destinationPath: frozen.destinationDirectory)
            try Task.checkCancellation()
            guard frozen.isCurrent(from: self, to: other) else { throw Self.stale }
            workspace.sharedFiles.openTransferBatch(workspace: workspace, plan: plan, fromBrowser: true)
        } catch {
            self.error = (error as? DaemonError)?.policyExplanation ?? error.localizedDescription
        }
    }

    private static var stale: DaemonError {
        DaemonError(message: L("文件端点、目录或选区已变化，请重新选择。"), code: "route_changed")
    }
}
