import AppKit
import SwiftUI

/// Keep selection, keyboard navigation, double-click and row dragging in
/// a single NSTableView. Layering SwiftUI drag gestures on an outline row
/// can swallow the click before AppKit has selected the file.
@MainActor
struct IndependentFileTable: NSViewRepresentable {
    let model: IndependentFilePaneModel
    let other: IndependentFilePaneModel
    let drag: IndependentFileDragSession
    let id: String
    let entries: [FileEntry]
    let selection: Set<Data>
    let location: IndependentFilePaneModel.Location?
    var copyTitle = L("复制到对栏")
    var finderFeedback: (IndependentFileFinderSelection.Feedback) -> Void = { _ in }

    private var enabled: Bool {
        location != nil && model.currentLocation == location && !model.busy
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = EntryScrollView()
        let table = EntryTableView()
        let coordinator = context.coordinator
        table.headerView = nil
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.rowHeight = 24
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let column = NSTableColumn(identifier: .init("entry"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.openRow(_:))
        table.activateSelection = { [weak coordinator = context.coordinator] row in
            coordinator?.activate(row: row) ?? false
        }
        table.rowMenu = { [weak coordinator] row, selection in
            coordinator?.rowMenu(row: row, selection: selection)
        }
        table.revealSelection = { [weak coordinator] event, table in
            coordinator?.revealSelection(event, in: table) ?? false
        }
        table.finishMouseDown = { [weak coordinator] in
            coordinator?.finishMouseDown()
        }
        table.registerForDraggedTypes([Coordinator.tokenType])
        scroll.registerForDraggedTypes([Coordinator.tokenType])
        scroll.validateDrop = { [weak coordinator, weak table] info in
            guard let table else { return [] }
            return coordinator?.validateDrop(info, in: table) ?? []
        }
        scroll.receiveDrop = { [weak coordinator, weak table] info in
            guard let table else { return false }
            return coordinator?.receiveDrop(info, in: table) ?? false
        }
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setDraggingSourceOperationMask([], forLocal: false)
        table.setAccessibilityIdentifier(id + "-list")
        scroll.hasVerticalScroller = true
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        let owner = context.coordinator
        let previous = owner.parent
        let reload = !owner.loaded || !previous.entries.elementsEqual(entries, by: {
            $0.id == $1.id && $0.kind == $1.kind && $0.size == $1.size && $0.modifiedUnix == $1.modifiedUnix
        })
        owner.updating = true
        defer { owner.updating = false }
        owner.parent = self
        table.isEnabled = enabled
        if reload {
            owner.loaded = true
            table.reloadData()
        }
        let indices = IndexSet(entries.indices.filter { selection.contains(entries[$0].id) })
        if indices != table.selectedRowIndexes {
            table.selectRowIndexes(indices, byExtendingSelection: false)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        static let tokenType = NSPasteboard.PasteboardType("com.agent2ssh.native.independent-file-transfer")
        var parent: IndependentFileTable
        var updating = false
        var loaded = false
        private var dragToken: UUID?
        private var dragging = false

        init(_ parent: IndependentFileTable) { self.parent = parent }
        func numberOfRows(in tableView: NSTableView) -> Int { parent.entries.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard parent.entries.indices.contains(row) else { return nil }
            let entry = parent.entries[row]
            let name = NSTextField(labelWithString: entry.name)
            name.lineBreakMode = .byTruncatingMiddle
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            name.setContentHuggingPriority(.defaultLow, for: .horizontal)
            name.setAccessibilityIdentifier(parent.id + "-row-" + entry.id.map { String(format: "%02x", $0) }.joined())
            let iconName = switch entry.kind {
            case .directory: "folder"
            case .regular: "doc"
            case .symlink: "link"
            case .other: "doc.questionmark"
            }
            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: iconName, accessibilityDescription: nil)
            icon.contentTintColor = entry.isDirectory ? .controlAccentColor : .secondaryLabelColor
            let rowView = NSStackView(views: [icon, name])
            rowView.spacing = 8
            rowView.alignment = .centerY
            var metadata = [String]()
            if !entry.isDirectory, let bytes = entry.size {
                metadata.append(ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file))
            }
            if let time = entry.modifiedUnix {
                metadata.append(Date(timeIntervalSince1970: time).formatted(date: .numeric, time: .shortened))
            }
            let detail = NSTextField(labelWithString: metadata.joined(separator: "   "))
            detail.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            detail.textColor = .secondaryLabelColor
            detail.lineBreakMode = .byTruncatingTail
            rowView.addArrangedSubview(detail)
            rowView.toolTip = entry.name
            return rowView
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, parent.enabled, let table = notification.object as? NSTableView else { return }
            parent.model.browser.selection = Set(table.selectedRowIndexes.compactMap { index in
                parent.entries.indices.contains(index) ? parent.entries[index].id : nil
            })
        }

        @objc func openRow(_ sender: NSTableView) {
            _ = activate(row: sender.clickedRow)
        }

        func activate(row: Int) -> Bool {
            let model = parent.model
            guard parent.enabled, parent.entries.indices.contains(row) else { return false }
            let entry = parent.entries[row]
            switch entry.kind {
            case .directory:
                model.open(entry)
            case .regular:
                model.browser.selection = [entry.id]
                model.openPreview()
            case .symlink, .other:
                return false
            }
            return true
        }

        private func entriesForAction(row: Int, selection: IndexSet) -> [FileEntry] {
            let rows = selection.contains(row) ? selection : IndexSet(integer: row)
            return rows.compactMap { parent.entries.indices.contains($0) ? parent.entries[$0] : nil }
        }

        func rowMenu(row: Int, selection: IndexSet) -> NSMenu? {
            guard parent.enabled, parent.entries.indices.contains(row) else { return nil }
            let entries = entriesForAction(row: row, selection: selection)
            let source = parent.model, target = parent.other
            let availability = IndependentFileTransferIntent.availability(from: source, to: target, entries: entries)
            let intent = try? availability.get()
            let details = switch availability {
            case let .success(intent):
                L("复制 \(intent.source.entries.count) 项") + " → " + target.endpointTitle + " · " + intent.destinationDirectory
            case let .failure(issue):
                issue.message
            }
            let menu = NSMenu()
            menu.autoenablesItems = false
            let item = NSMenuItem(title: parent.copyTitle, action: #selector(copyToOtherPane(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = intent
            item.isEnabled = intent != nil
            item.identifier = .init(parent.id + "-context-copy")
            item.setAccessibilityIdentifier(parent.id + "-context-copy")
            item.setAccessibilityHelp(details)
            menu.addItem(item)
            let destination = NSMenuItem(title: details, action: nil, keyEquivalent: "")
            destination.isEnabled = false
            destination.setAccessibilityIdentifier(parent.id + "-context-destination")
            menu.addItem(destination)
            if let selection = IndependentFileFinderSelection(pane: source, location: parent.location, entries: entries),
               !IndependentFileFinderSelection.editorHasPriority(in: source) {
                menu.addItem(.separator())
                let reveal = NSMenuItem(title: L("在 Finder 中显示"), action: #selector(revealInFinder(_:)), keyEquivalent: "")
                reveal.target = self
                reveal.representedObject = selection
                reveal.isEnabled = true
                reveal.identifier = .init(parent.id + "-context-show-in-finder")
                reveal.setAccessibilityIdentifier(parent.id + "-context-show-in-finder")
                menu.addItem(reveal)
            }
            return menu
        }

        @objc private func copyToOtherPane(_ sender: NSMenuItem) {
            guard let intent = sender.representedObject as? IndependentFileTransferIntent else { return }
            let source = parent.model, target = parent.other
            Task { await source.previewTransfer(to: target, intent: intent) }
        }

        @objc private func revealInFinder(_ sender: NSMenuItem) {
            guard let selection = sender.representedObject as? IndependentFileFinderSelection else { return }
            _ = reveal(selection)
        }

        func revealSelection(_ event: NSEvent, in table: NSTableView) -> Bool {
            guard IndependentFileFinderSelection.matchesShortcut(character: event.charactersIgnoringModifiers,
                    modifiers: event.modifierFlags, tableHasFocus: table.window?.firstResponder === table,
                    editorHasPriority: IndependentFileFinderSelection.editorHasPriority(in: parent.model))
            else { return false }
            let entries = table.selectedRowIndexes.compactMap { index in
                parent.entries.indices.contains(index) ? parent.entries[index] : nil
            }
            guard let selection = IndependentFileFinderSelection(pane: parent.model, location: parent.location,
                                                                  entries: entries) else { return false }
            return reveal(selection)
        }

        private func reveal(_ selection: IndependentFileFinderSelection) -> Bool {
            guard let feedback = selection.reveal(in: parent.model) else { return false }
            parent.finderFeedback(feedback)
            return true
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard parent.enabled, parent.entries.indices.contains(row) else { return nil }
            let gesture = (tableView as? EntryTableView)?.dragOrigin
            let anchor = gesture?.row ?? row
            let originalSelection = gesture?.selection ?? tableView.selectedRowIndexes
            let rows = originalSelection.contains(anchor) ? originalSelection : IndexSet(integer: anchor)
            guard rows.contains(row) else { return nil }
            if dragToken == nil {
                let entries = entriesForAction(row: anchor, selection: originalSelection)
                dragToken = parent.drag.start(entries: entries, from: parent.model, to: parent.other)
            }
            guard let dragToken else { return nil }
            let item = NSPasteboardItem()
            item.setString(dragToken.uuidString, forType: Self.tokenType)
            return item
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                       willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
            dragging = true
            session.draggingFormation = .stack
            if let original = (tableView as? EntryTableView)?.dragOrigin,
               original.selection.count > 1, original.selection.contains(original.row),
               tableView.selectedRowIndexes != original.selection {
                tableView.selectRowIndexes(original.selection, byExtendingSelection: false)
            }
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                       endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            dragging = false
            finishMouseDown()
        }

        func finishMouseDown() {
            guard !dragging, let dragToken else { return }
            parent.drag.end(dragToken)
            self.dragToken = nil
        }

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo,
                       proposedRow row: Int, proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
            let operation = validateDrop(info, in: tableView)
            if operation == .copy { tableView.setDropRow(-1, dropOperation: .on) }
            return operation
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
                       row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            receiveDrop(info, in: tableView)
        }

        func validateDrop(_ info: NSDraggingInfo, in tableView: NSTableView) -> NSDragOperation {
            guard parent.enabled, let origin = info.draggingSource as? NSTableView, origin !== tableView,
                  let token = dropToken(info),
                  let count = parent.drag.itemCount(token, from: parent.other, to: parent.model) else { return [] }
            info.numberOfValidItemsForDrop = count
            return .copy
        }

        func receiveDrop(_ info: NSDraggingInfo, in tableView: NSTableView) -> Bool {
            guard parent.enabled, let origin = info.draggingSource as? NSTableView, origin !== tableView,
                  let token = dropToken(info) else { return false }
            let source = parent.other, target = parent.model
            guard let intent = parent.drag.take(token, from: source, to: target) else { return false }
            Task { await source.previewTransfer(to: target, intent: intent) }
            return true
        }

        private func dropToken(_ info: NSDraggingInfo) -> UUID? {
            guard let value = info.draggingPasteboard.string(forType: Self.tokenType) else { return nil }
            return UUID(uuidString: value)
        }
    }
}

@MainActor
private final class EntryScrollView: NSScrollView {
    var validateDrop: ((NSDraggingInfo) -> NSDragOperation)?
    var receiveDrop: ((NSDraggingInfo) -> Bool)?

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        validateDrop?(sender) ?? []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        validateDrop?(sender) ?? []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        receiveDrop?(sender) ?? false
    }
}

@MainActor
private final class EntryTableView: NSTableView {
    var activateSelection: ((Int) -> Bool)?
    var rowMenu: ((Int, IndexSet) -> NSMenu?)?
    var revealSelection: ((NSEvent, NSTableView) -> Bool)?
    var finishMouseDown: (() -> Void)?
    private(set) var dragOrigin: (row: Int, selection: IndexSet)?

    override func mouseDown(with event: NSEvent) {
        let row = row(at: convert(event.locationInWindow, from: nil))
        let modifiers = event.modifierFlags.intersection([.command, .shift])
        if row >= 0, modifiers.isEmpty { dragOrigin = (row, selectedRowIndexes) }
        defer {
            dragOrigin = nil
            finishMouseDown?()
        }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        return rowMenu?(row, selectedRowIndexes) ?? super.menu(for: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        revealWithKeyboard(event) || super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if revealWithKeyboard(event) { return }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if (event.keyCode == 36 || event.keyCode == 76), modifiers.isEmpty, isEnabled,
           selectedRowIndexes.count == 1, activateSelection?(selectedRow) == true {
            return
        }
        super.keyDown(with: event)
    }

    private func revealWithKeyboard(_ event: NSEvent) -> Bool {
        guard isEnabled, !event.isARepeat, let window, window.isKeyWindow, event.window === window,
              window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor else { return false }
        return revealSelection?(event, self) == true
    }
}
