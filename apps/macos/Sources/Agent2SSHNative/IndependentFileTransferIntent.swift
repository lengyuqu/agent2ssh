import Foundation
import Observation

/// The states of both panes when the user chooses a transfer, before the
/// pasteboard callback or any directory reads can suspend.
@MainActor
struct IndependentFileTransferIntent {
    enum Block: Error, Equatable {
        case differentWindow, busy, localOnly, emptySelection, untransferable, changed
        case sourceDirectory(IndependentFilePaneModel.LocationIssue)
        case destinationDirectory(IndependentFilePaneModel.LocationIssue)
        case unsupportedService, unsupportedSameHost, sameHostPath(String)

        var message: String {
            switch self {
            case .differentWindow, .changed: L("文件端点、目录或选区已变化，请重新选择。")
            case .busy: L("正在处理…")
            case .localOnly: L("请选择远端传输目标。")
            case .emptySelection: L("请选择要复制的文件或目录")
            case .untransferable: L("请选择普通文件或目录。符号链接与特殊文件不参与传输。")
            case let .sourceDirectory(issue): L("来源：\(issue.message)")
            case let .destinationDirectory(issue): L("目标：\(issue.message)")
            case .unsupportedService: L("此服务未就绪或不支持独立文件传输，请核对服务和主机后重试。")
            case .unsupportedSameHost: L("请更新所选服务以支持同主机复制。")
            case let .sameHostPath(message): message
            }
        }
    }

    struct PaneOptions: Equatable {
        let revision: UUID
        let sort: FileSort
        let filter: Data
        let showHidden: Bool
        let typeFilter: IndependentFilePaneModel.TypeFilter

        @MainActor init(_ pane: IndependentFilePaneModel) {
            let browser = pane.browser
            revision = pane.transferRevision
            sort = browser.sort
            filter = Data(browser.filter.utf8)
            showHidden = browser.showHidden
            typeFilter = pane.typeFilter
        }
    }

    let source: ManagedFileBatchSource
    let destination: ManagedFileEndpoint
    let destinationDirectory: String
    private let originPane: ObjectIdentifier
    private let targetPane: ObjectIdentifier
    private let origin: IndependentFilePaneModel.Location
    private let target: IndependentFilePaneModel.Location
    private let originOptions: PaneOptions
    private let targetOptions: PaneOptions
    private let usesSelection: Bool
    private let selected: [Data]
    private let appendedRevision: UUID?

    init?(from: IndependentFilePaneModel, to: IndependentFilePaneModel, entries: [FileEntry]? = nil,
          includingAppended: Bool = false) {
        guard case let .success(intent) = Self.availability(from: from, to: to, entries: entries,
                                                            includingAppended: includingAppended) else { return nil }
        self = intent
    }

    static func availability(from: IndependentFilePaneModel, to: IndependentFilePaneModel,
                             entries: [FileEntry]? = nil, includingAppended: Bool = false) -> Result<Self, Block> {
        guard from !== to, from.workspace === to.workspace else { return .failure(.differentWindow) }
        guard !from.busy, !to.busy else { return .failure(.busy) }
        guard let origin = from.currentLocation, let sourceEndpoint = from.endpoint else {
            return .failure(.sourceDirectory(from.locationIssue ?? .endpoint))
        }
        guard let target = to.currentLocation, let destination = to.endpoint else {
            return .failure(.destinationDirectory(to.locationIssue ?? .endpoint))
        }
        guard sourceEndpoint.route != nil || destination.route != nil else { return .failure(.localOnly) }
        let workspace = from.workspace
        if workspace.remoteServiceName != nil, sourceEndpoint.route == nil || destination.route == nil {
            guard workspace.fileBrowser.transfer == nil else { return .failure(.busy) }
            guard workspace.supportsShared("sftp.browser.attach"), workspace.supportsShared("sftp.terminal.client_directory"),
                  workspace.matchesDirectoryQueueProfile, workspace.browserRecoveryScope != nil
            else { return .failure(.unsupportedService) }
        }
        let selected = entries ?? from.selectedEntries
        guard !selected.isEmpty || (includingAppended && !from.appendedFiles.isEmpty) else {
            return .failure(.emptySelection)
        }
        guard selected.allSatisfy(\.transferable) else { return .failure(.untransferable) }
        guard let source = from.transferSource(entries: selected, includingAppended: includingAppended) else {
            return .failure(.changed)
        }
        if ManagedFileCopyLocation.sameHost(source.endpoint, destination) {
            guard workspace.supportsShared(ManagedFileCopyLocation.sameHostCapability) else {
                return .failure(.unsupportedSameHost)
            }
            do {
                try ManagedFileCopyLocation.validateSameHostPaths(source: source.directory, entries: source.entries,
                                                                 destination: to.directory)
            } catch {
                return .failure(.sameHostPath((error as? DaemonError)?.message ?? error.localizedDescription))
            }
        }
        return .success(Self(from: from, to: to, origin: origin, target: target, source: source,
                             destination: destination, selected: selected.map(\.id), usesSelection: entries == nil,
                             includingAppended: includingAppended))
    }

    private init(from: IndependentFilePaneModel, to: IndependentFilePaneModel, origin: IndependentFilePaneModel.Location,
                 target: IndependentFilePaneModel.Location, source: ManagedFileBatchSource, destination: ManagedFileEndpoint,
                 selected: [Data], usesSelection: Bool, includingAppended: Bool) {
        self.source = source
        self.destination = destination
        destinationDirectory = to.directory
        originPane = ObjectIdentifier(from)
        targetPane = ObjectIdentifier(to)
        self.origin = origin
        self.target = target
        originOptions = PaneOptions(from)
        targetOptions = PaneOptions(to)
        self.usesSelection = usesSelection
        self.selected = selected
        appendedRevision = includingAppended ? from.appendedRevision : nil
    }

    func matchesDirection(from: IndependentFilePaneModel, to: IndependentFilePaneModel) -> Bool {
        originPane == ObjectIdentifier(from) && targetPane == ObjectIdentifier(to)
    }

    func isCurrent(from: IndependentFilePaneModel, to: IndependentFilePaneModel) -> Bool {
        guard matchesDirection(from: from, to: to),
              from.currentLocation == origin, to.currentLocation == target,
              PaneOptions(from) == originOptions, PaneOptions(to) == targetOptions,
              appendedRevision.map({ $0 == from.appendedRevision }) ?? true else { return false }
        if usesSelection {
            guard selected == from.selectedEntries.map(\.id) else { return false }
            return from.transferSource(includingAppended: appendedRevision != nil) != nil
        }
        return from.transferSource(entries: source.entries) != nil
    }
}

/// The pasteboard carries only a per-gesture token. All endpoint and path data
/// belong to the originating file window and never come from a drop provider.
@MainActor @Observable
final class IndependentFileDragSession {
    private var pending: (token: UUID, intent: IndependentFileTransferIntent)?

    func start(entry: FileEntry, from: IndependentFilePaneModel, to: IndependentFilePaneModel) -> UUID? {
        start(entries: from.browser.selection.contains(entry.id) ? nil : [entry], from: from, to: to)
    }

    func start(entries: [FileEntry]?, from: IndependentFilePaneModel, to: IndependentFilePaneModel) -> UUID? {
        pending = nil
        guard let intent = IndependentFileTransferIntent(from: from, to: to, entries: entries) else { return nil }
        let token = UUID()
        pending = (token, intent)
        return token
    }

    func feedback(from: IndependentFilePaneModel, to: IndependentFilePaneModel)
        -> Result<IndependentFileTransferIntent, IndependentFileTransferIntent.Block>? {
        guard let intent = pending?.intent, intent.matchesDirection(from: from, to: to) else { return nil }
        guard !from.busy, !to.busy, intent.isCurrent(from: from, to: to) else { return .failure(.changed) }
        return .success(intent)
    }

    func accepts(from: IndependentFilePaneModel, to: IndependentFilePaneModel) -> Bool {
        if case .success? = feedback(from: from, to: to) { return true }
        return false
    }

    func itemCount(_ token: UUID, from: IndependentFilePaneModel, to: IndependentFilePaneModel) -> Int? {
        guard pending?.token == token, case let .success(intent)? = feedback(from: from, to: to) else { return nil }
        return intent.source.entries.count
    }

    func take(_ token: UUID, from: IndependentFilePaneModel, to: IndependentFilePaneModel)
        -> IndependentFileTransferIntent? {
        guard let pending, pending.token == token, pending.intent.matchesDirection(from: from, to: to) else {
            return nil
        }
        let valid = accepts(from: from, to: to)
        self.pending = nil
        return valid ? pending.intent : nil
    }

    func end(_ token: UUID) {
        if pending?.token == token { pending = nil }
    }
}
