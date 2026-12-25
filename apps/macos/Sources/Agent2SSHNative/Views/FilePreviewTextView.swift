import AppKit
import SwiftUI

/// The read-only text surface of the preview: an `NSTextView` inside an
/// `NSScrollView`. It exists so selection and Copy return the exact source
/// string (including tabs, CRLF and a trailing newline), long lines scroll
/// horizontally instead of wrapping, and syntax colors are display attributes
/// on the same characters — never a rewritten copy of the text.
struct PreviewTextPane: NSViewRepresentable {
    let text: String
    let fileName: String
    let requestID: UUID
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PreviewScrollView {
        let scroll = PreviewScrollView()
        let textView = PreviewReadOnlyTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
        Self.configure(scroll: scroll, textView: textView)
        textView.onEscape = onEscape
        context.coordinator.attach(scroll: scroll, textView: textView)
        return scroll
    }

    func updateNSView(_ scroll: PreviewScrollView, context: Context) {
        guard let textView = scroll.documentView as? PreviewReadOnlyTextView else { return }
        textView.onEscape = onEscape
        context.coordinator.update(text: text, fileName: fileName, requestID: requestID,
                                   scroll: scroll, textView: textView)
    }

    static func dismantleNSView(_ scroll: PreviewScrollView, coordinator: Coordinator) {
        coordinator.dismantle()
    }

    private static func configure(scroll: PreviewScrollView, textView: PreviewReadOnlyTextView) {
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.scrollerStyle = .overlay
        scroll.setAccessibilityIdentifier("file-preview-scroll")

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = false
        textView.usesFontPanel = false
        textView.usesFindBar = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.drawsBackground = true
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = []
        if let container = textView.textContainer {
            container.lineFragmentPadding = 0
            container.widthTracksTextView = false
            container.heightTracksTextView = false
            container.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                             height: CGFloat.greatestFiniteMagnitude)
        }
        textView.setAccessibilityIdentifier("file-preview-text")
        scroll.documentView = textView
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
        private var appliedText: String?
        private var appliedRequestID: UUID?
        private weak var previousResponder: NSResponder?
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
            if previousResponder == nil, let window = textView.window,
               window.firstResponder !== textView {
                previousResponder = window.firstResponder
            }
            scrollView = scroll
            self.textView = textView
            let palette = PreviewPalette.current(for: textView.effectiveAppearance)
            let textChanged = appliedText != text || appliedRequestID != requestID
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
                appliedText = text
                appliedRequestID = requestID
                model.cancel()
            }
            currentPalette = palette
            currentStyle = style
            scroll.backgroundColor = style.background
            textView.backgroundColor = style.background
            let base = PreviewHighlightRenderer.plain(text: text, style: style)
            apply(base, preserveSelection: !textChanged, resetScroll: textChanged,
                  resetWidth: textChanged, style: style)
            model.highlight(text: text, fileName: fileName, requestID: requestID,
                            palette: palette, style: style)
        }

        func refreshPalette() {
            guard let textView, appliedText != nil else { return }
            let palette = PreviewPalette.current(for: textView.effectiveAppearance)
            guard palette != currentPalette else { return }
            let style = PreviewHighlightStyle(palette: palette)
            currentPalette = palette
            currentStyle = style
            scrollView?.backgroundColor = style.background
            textView.backgroundColor = style.background
            apply(PreviewHighlightRenderer.plain(text: currentText, style: style),
                  preserveSelection: true, resetScroll: false, resetWidth: false, style: style)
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
            apply(highlighted, preserveSelection: true, resetScroll: false,
                  resetWidth: false, style: style)
        }

        private func apply(_ attributed: NSAttributedString, preserveSelection: Bool,
                           resetScroll: Bool, resetWidth: Bool, style: PreviewHighlightStyle) {
            guard let textView else { return }
            let selection = preserveSelection ? textView.selectedRanges : nil
            let origin = scrollView?.contentView.bounds.origin ?? .zero
            textView.textStorage?.setAttributedString(attributed)
            textView.typingAttributes = [.font: style.font, .foregroundColor: style.plainColor]
            if let selection,
               selection.allSatisfy({ $0.rangeValue.location != NSNotFound
                   && $0.rangeValue.location + $0.rangeValue.length <= attributed.length }) {
                textView.selectedRanges = selection
            }
            if let scroll = scrollView {
                if resetWidth {
                    let clip = scroll.contentSize
                    textView.frame = NSRect(x: 0, y: 0, width: max(clip.width, 1),
                                            height: max(clip.height, 1))
                }
                let target = resetScroll ? .zero : origin
                scroll.contentView.scroll(to: target)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }

        func dismantle() {
            if let textView, let window = textView.window,
               window.firstResponder === textView,
               let previous = previousResponder as? NSView, previous.window === window {
                window.makeFirstResponder(previous)
            }
            previousResponder = nil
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

/// Slim `NSScrollView` that keeps the document view at least as large as the
/// visible area while letting it grow horizontally for unwrapped lines.
@MainActor
final class PreviewScrollView: NSScrollView {
    override func layout() {
        super.layout()
        guard let document = documentView else { return }
        let clip = contentSize
        if document.frame.width < clip.width {
            document.frame.size.width = clip.width
        }
        if document.frame.height < clip.height {
            document.frame.size.height = clip.height
        }
    }
}

/// Read-only `NSTextView`. Selection and Copy stay standard; every edit entry
/// point is refused so nothing in the overlay can change the source string.
@MainActor
final class PreviewReadOnlyTextView: NSTextView {
    var onAppearanceChange: (() -> Void)?
    var onEscape: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53,
           event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty {
            onEscape?()
            return
        }
        super.keyDown(with: event)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        false
    }

    override func paste(_ sender: Any?) {}
    override func pasteAsPlainText(_ sender: Any?) {}
    override func pasteAsRichText(_ sender: Any?) {}
    override func cut(_ sender: Any?) {}
    override func delete(_ sender: Any?) {}
    override func insertText(_ insertString: Any, replacementRange: NSRange) {}
    override func insertNewline(_ sender: Any?) {}
}
