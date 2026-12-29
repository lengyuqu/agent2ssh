import AppKit
import Darwin

/// Resolve only a selection from the local pane that supplied it.
@MainActor
struct IndependentFileFinderSelection {
    enum Feedback: Equatable {
        case requested(Int)
        case selectionChanged
        case unavailable(String)

        var message: String {
            switch self {
            case let .requested(count): L("已请求在 Finder 中显示 \(count) 项。")
            case .selectionChanged: L("文件选择已变化，请重新选择后再试。")
            case let .unavailable(name): L("无法在 Finder 中显示「\(name)」，请刷新目录后再试。")
            }
        }

        var failed: Bool {
            if case .requested = self { return false }
            return true
        }
    }

    private let paneID: UUID
    private let location: IndependentFilePaneModel.Location
    private let entries: [FileEntry]

    init?(pane: IndependentFilePaneModel, location: IndependentFilePaneModel.Location?, entries: [FileEntry]) {
        guard pane.choice == .local, !pane.busy, !entries.isEmpty, let location,
              location.binding.choice == .local, pane.currentLocation == location else { return nil }
        paneID = pane.id
        self.location = location
        self.entries = entries
    }

    static func matchesShortcut(character: String?, modifiers: NSEvent.ModifierFlags,
                                tableHasFocus: Bool, editorHasPriority: Bool) -> Bool {
        tableHasFocus && !editorHasPriority && character?.lowercased() == "r"
            && modifiers.intersection(NativeKeyboardInput.editingModifiers) == .command
    }

    static func editorHasPriority(in pane: IndependentFilePaneModel) -> Bool {
        pane.workspace.fileBrowser.editor != nil || pane.workspace.fileBrowser.openingEditor
    }

    func reveal(in pane: IndependentFilePaneModel, activate: ([URL]) -> Void = {
        NSWorkspace.shared.activateFileViewerSelecting($0)
    }) -> Feedback? {
        guard pane.id == paneID, pane.choice == .local, !Self.editorHasPriority(in: pane) else { return nil }
        guard !pane.busy, pane.currentLocation == location,
              let directory = String(data: location.directory, encoding: .utf8), directory.hasPrefix("/") else {
            return .selectionChanged
        }
        let visibleIDs = Set(pane.visibleEntries.map(\.id))
        guard entries.allSatisfy({ visibleIDs.contains($0.id) }) else { return .selectionChanged }

        var urls: [URL] = []
        for entry in entries {
            guard FilePath.validName(entry.name) else { return .unavailable(entry.name) }
            let path = FilePath.join(directory, entry.name)
            var metadata = stat()
            // lstat checks the entry itself so Finder can reveal symlinks, including dangling links.
            guard lstat(path, &metadata) == 0 else { return .unavailable(entry.name) }
            urls.append(URL(fileURLWithPath: path, isDirectory: entry.isDirectory))
        }
        activate(urls)
        return .requested(urls.count)
    }
}
