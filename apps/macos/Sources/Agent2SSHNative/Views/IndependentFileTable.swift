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

    private var enabled: Bool {
        location != nil && model.currentLocation == location && !model.busy
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let table = EntryTableView()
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
        table.registerForDraggedTypes([Coordinator.tokenType])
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

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard parent.enabled, parent.entries.indices.contains(row),
                  let token = parent.drag.start(entry: parent.entries[row], from: parent.model, to: parent.other)
            else { return nil }
            let item = NSPasteboardItem()
            item.setString(token.uuidString, forType: Self.tokenType)
            return item
        }

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo,
                       proposedRow row: Int, proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
            guard parent.enabled, let origin = info.draggingSource as? NSTableView, origin !== tableView,
                  parent.drag.accepts(from: parent.other, to: parent.model) else { return [] }
            tableView.setDropRow(-1, dropOperation: .on)
            return .copy
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
                       row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            guard parent.enabled, let origin = info.draggingSource as? NSTableView, origin !== tableView else { return false }
            let source = parent.other, target = parent.model
            // The table may request one pasteboard writer per selected row.
            // Only the latest token matches and represents the entire selection.
            for item in info.draggingPasteboard.pasteboardItems ?? [] {
                guard let raw = item.string(forType: Self.tokenType), let token = UUID(uuidString: raw),
                      let intent = parent.drag.take(token, from: source, to: target) else { continue }
                Task { await source.previewTransfer(to: target, intent: intent) }
                return true
            }
            return false
        }
    }
}

@MainActor
private final class EntryTableView: NSTableView {
    var activateSelection: ((Int) -> Bool)?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if (event.keyCode == 36 || event.keyCode == 76), modifiers.isEmpty, isEnabled,
           selectedRowIndexes.count == 1, activateSelection?(selectedRow) == true {
            return
        }
        super.keyDown(with: event)
    }
}
