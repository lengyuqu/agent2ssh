import Foundation

/// The states of both panes when the user chooses a transfer, before the
/// pasteboard callback or any directory reads can suspend.
@MainActor
struct IndependentFileTransferIntent {
    struct PaneOptions: Equatable {
        let sort: FileSort
        let filter: Data
        let showHidden: Bool
        let typeFilter: IndependentFilePaneModel.TypeFilter

        @MainActor init(_ pane: IndependentFilePaneModel) {
            let browser = pane.browser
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
        guard from !== to, from.workspace === to.workspace, !from.busy, !to.busy,
              let origin = from.currentLocation, let target = to.currentLocation,
              let source = from.transferSource(entries: entries, includingAppended: includingAppended), let destination = to.endpoint,
              source.endpoint.route != nil || destination.route != nil else { return nil }
        self.source = source
        self.destination = destination
        destinationDirectory = to.directory
        originPane = ObjectIdentifier(from)
        targetPane = ObjectIdentifier(to)
        self.origin = origin
        self.target = target
        originOptions = PaneOptions(from)
        targetOptions = PaneOptions(to)
        usesSelection = entries == nil
        selected = (entries ?? from.selectedEntries).map(\.id)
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
@MainActor
final class IndependentFileDragSession {
    private var pending: (token: UUID, intent: IndependentFileTransferIntent)?

    func start(entry: FileEntry, from: IndependentFilePaneModel, to: IndependentFilePaneModel) -> UUID? {
        pending = nil
        let entries = from.browser.selection.contains(entry.id) ? nil : [entry]
        guard let intent = IndependentFileTransferIntent(from: from, to: to, entries: entries) else { return nil }
        let token = UUID()
        pending = (token, intent)
        return token
    }

    func accepts(from: IndependentFilePaneModel, to: IndependentFilePaneModel) -> Bool {
        pending?.intent.matchesDirection(from: from, to: to) == true
    }

    func take(_ token: UUID, from: IndependentFilePaneModel, to: IndependentFilePaneModel)
        -> IndependentFileTransferIntent? {
        guard let pending, pending.token == token, pending.intent.matchesDirection(from: from, to: to) else {
            return nil
        }
        self.pending = nil
        return pending.intent
    }
}
