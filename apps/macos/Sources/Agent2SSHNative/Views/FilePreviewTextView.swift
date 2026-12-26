import AppKit
import SwiftUI

/// Bridges the selected document into its native text and find controls.
struct PreviewTextPane: NSViewRepresentable {
    let text: String
    let fileName: String
    let requestID: UUID
    let clipboard: ClipboardCopyCenter
    let reportCopy: (String, Bool) -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> FilePreviewDocumentView {
        let view = FilePreviewDocumentView()
        context.coordinator.attach(scroll: view.scroll, textView: view.textView)
        return view
    }

    func updateNSView(_ view: FilePreviewDocumentView, context: Context) {
        view.configure(text: text, requestID: requestID, clipboard: clipboard,
                       reportCopy: reportCopy, onEscape: onEscape)
        context.coordinator.update(text: text, fileName: fileName, requestID: requestID,
                                   scroll: view.scroll, textView: view.textView)
    }

    static func dismantleNSView(_ view: FilePreviewDocumentView, coordinator: Coordinator) {
        view.dismantle()
        coordinator.dismantle()
    }

    @MainActor
    final class Coordinator: NSObject {
        private let model = PreviewHighlightModel()
        private weak var scrollView: PreviewScrollView?
        private weak var textView: PreviewReadOnlyTextView?

        private var currentText = ""
        private var currentFileName = ""
        private var currentRequestID: UUID?
        private var currentPalette: PreviewPalette?
        private var currentStyle: PreviewHighlightStyle?
        private var observations: [NSObjectProtocol] = []

        func attach(scroll: PreviewScrollView, textView: PreviewReadOnlyTextView) {
            scrollView = scroll
            self.textView = textView
            model.onUpdate = { [weak self] in self?.applyModelResult() }
            textView.onAppearanceChange = { [weak self] in self?.refreshPalette() }
            let workspace = NSWorkspace.shared.notificationCenter
            observations.append(workspace.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.refreshPalette() }
                })
        }

        func update(text: String, fileName: String, requestID: UUID,
                    scroll: PreviewScrollView, textView: PreviewReadOnlyTextView) {
            scrollView = scroll
            self.textView = textView
            let palette = PreviewPalette.current(for: textView.effectiveAppearance)
            let textChanged = currentRequestID != requestID
            let paletteChanged = currentPalette != palette
            guard textChanged || paletteChanged else { return }
            let style: PreviewHighlightStyle
            if let currentStyle, currentStyle.palette == palette {
                style = currentStyle
            } else {
                style = PreviewHighlightStyle(palette: palette)
            }
            if textChanged {
                // Whatever was on screen belongs to the previous request: drop
                // it before showing any part of the new document.
                currentText = text
                currentFileName = fileName
                currentRequestID = requestID
                model.cancel()
            }
            currentPalette = palette
            currentStyle = style
            scroll.backgroundColor = style.background
            textView.backgroundColor = style.background
            if textChanged {
                textView.textStorage?.setAttributedString(PreviewHighlightRenderer.plain(text: text, style: style))
                textView.setSelectedRange(NSRange(location: 0, length: 0))
                scroll.resetPosition()
            } else {
                applyPlainColors(style)
            }
            model.highlight(text: text, fileName: fileName, requestID: requestID,
                            palette: palette, style: style)
        }

        func refreshPalette() {
            guard let textView, currentRequestID != nil else { return }
            let palette = PreviewPalette.current(for: textView.effectiveAppearance)
            guard palette != currentPalette else { return }
            let style = PreviewHighlightStyle(palette: palette)
            currentPalette = palette
            currentStyle = style
            scrollView?.backgroundColor = style.background
            textView.backgroundColor = style.background
            applyPlainColors(style)
            if let requestID = currentRequestID {
                model.highlight(text: currentText, fileName: currentFileName, requestID: requestID,
                                palette: palette, style: style)
            }
        }

        private func applyModelResult() {
            guard let highlighted = model.highlighted,
                  let requestID = model.requestID, requestID == currentRequestID,
                  model.language == PreviewLanguage.detect(fileName: currentFileName),
                  model.palette == currentPalette,
                  let style = currentStyle,
                  highlighted.string == currentText else { return }
            guard let storage = textView?.textStorage else { return }
            let range = NSRange(location: 0, length: highlighted.length)
            storage.beginEditing()
            highlighted.enumerateAttribute(.foregroundColor, in: range) { value, run, _ in
                storage.addAttribute(.foregroundColor, value: value ?? style.plainColor, range: run)
            }
            storage.endEditing()
        }

        private func applyPlainColors(_ style: PreviewHighlightStyle) {
            guard let storage = textView?.textStorage else { return }
            storage.addAttribute(.foregroundColor, value: style.plainColor,
                                 range: NSRange(location: 0, length: storage.length))
        }

        func dismantle() {
            model.onUpdate = nil
            model.cancel()
            for observation in observations {
                NSWorkspace.shared.notificationCenter.removeObserver(observation)
            }
            observations.removeAll()
            textView?.onAppearanceChange = nil
            textView = nil
            scrollView = nil
        }
    }
}

/// Keeps the document at least as large as the viewport. In wrap mode the
/// viewport also supplies the line width, including after the pane is resized.
@MainActor
final class PreviewScrollView: NSScrollView {
    private(set) var wraps = false

    func setWraps(_ value: Bool) {
        guard value != wraps, let textView = documentView as? NSTextView,
              let container = textView.textContainer else { return }
        let origin = contentView.bounds.origin
        let anchor = origin.y > 0 ? textView.characterIndexForInsertion(at: origin) : 0

        wraps = value
        textView.isHorizontallyResizable = !value
        hasHorizontalScroller = !value
        container.widthTracksTextView = false
        fitDocumentWidth(textView)
        container.containerSize = NSSize(width: value ? wrapWidth(textView) : .greatestFiniteMagnitude,
                                         height: .greatestFiniteMagnitude)
        container.widthTracksTextView = value
        if anchor > 0 {
            textView.scrollRangeToVisible(NSRange(location: anchor, length: 0))
        }
        let y = anchor > 0 ? contentView.bounds.origin.y : origin.y
        moveOrigin(to: NSPoint(x: 0, y: y))
    }

    func resetPosition() {
        if let documentView {
            documentView.setFrameSize(NSSize(width: max(contentSize.width, 1),
                                             height: max(contentSize.height, 1)))
        }
        moveOrigin(to: .zero)
    }

    private func wrapWidth(_ textView: NSTextView) -> CGFloat {
        max(contentSize.width - 2 * textView.textContainerInset.width, 1)
    }

    private func fitDocumentWidth(_ textView: NSTextView) {
        let width = max(contentSize.width, 1)
        if textView.frame.width != width {
            textView.setFrameSize(NSSize(width: width, height: textView.frame.height))
        }
    }

    private func moveOrigin(to point: NSPoint) {
        var bounds = contentView.bounds
        bounds.origin = point
        contentView.scroll(to: contentView.constrainBoundsRect(bounds).origin)
        reflectScrolledClipView(contentView)
    }

    override func layout() {
        super.layout()
        guard let document = documentView as? NSTextView else { return }
        let clip = contentSize
        if wraps || document.frame.width < clip.width {
            fitDocumentWidth(document)
        }
        if wraps, let container = document.textContainer, container.containerSize.width != wrapWidth(document) {
            container.containerSize.width = wrapWidth(document)
        }
        if document.frame.height < clip.height {
            document.frame.size.height = clip.height
        }
    }
}

/// Read-only NSTextView with a single, redacted path to the pasteboard.
@MainActor
final class PreviewReadOnlyTextView: NSTextView {
    var onAppearanceChange: (() -> Void)?
    var onCopy: ((String) -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

    override func copy(_ sender: Any?) {
        guard let source = textStorage?.string as NSString? else { return }
        let pieces = selectedRanges.map(\.rangeValue).filter {
            $0.location != NSNotFound && $0.length > 0 && NSMaxRange($0) <= source.length
        }
        guard !pieces.isEmpty else { return }
        onCopy?(pieces.map(source.substring(with:)).joined(separator: "\n"))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let copy = NSMenuItem(title: L("复制"), action: #selector(PreviewReadOnlyTextView.copy(_:)), keyEquivalent: "")
        copy.target = self
        menu.addItem(copy)
        let select = NSMenuItem(title: L("全选"), action: #selector(selectAll(_:)), keyEquivalent: "")
        select.target = self
        menu.addItem(select)
        return menu
    }

    override func performFindPanelAction(_ sender: Any?) {}

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [] }
    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool { false }
    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool { false }
    override func dragSelection(with event: NSEvent, offset mouseOffset: NSSize, slideBack: Bool) -> Bool { false }

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool { false }
    override func paste(_ sender: Any?) {}
    override func pasteAsPlainText(_ sender: Any?) {}
    override func pasteAsRichText(_ sender: Any?) {}
    override func cut(_ sender: Any?) {}
    override func delete(_ sender: Any?) {}
    override func insertText(_ insertString: Any, replacementRange: NSRange) {}
    override func insertNewline(_ sender: Any?) {}
}
