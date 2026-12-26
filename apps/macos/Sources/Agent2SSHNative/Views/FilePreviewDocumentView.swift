import AppKit

/// Native controls and keyboard scope for one read-only preview.
@MainActor
final class FilePreviewDocumentView: NSView, NSSearchFieldDelegate {
    let scroll = PreviewScrollView()
    let textView = PreviewReadOnlyTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 320))

    let findButton = NSButton()
    let wrapButton = NSButton()
    let searchField = NSSearchField()
    let findCount = NSTextField(labelWithString: "")
    let previousButton = NSButton()
    let nextButton = NSButton()
    let closeFindButton = NSButton()
    private let findBar = NSStackView()
    private var findBarWidth: NSLayoutConstraint?

    private var keyMonitor: Any?
    private weak var previousResponder: NSResponder?
    private var requestID: UUID?
    private var text = ""
    private var closePreview: (() -> Void)?
    private weak var clipboard: ClipboardCopyCenter?
    private var reportCopy: ((String, Bool) -> Void)?
    private var copyTask: Task<Void, Never>?

    private var findTask: Task<Void, Never>?
    private var findToken = UUID()
    private var query: String?
    private var matches = FilePreviewMatches()
    private var indicatedRange: NSRange?

    init() {
        super.init(frame: .zero)
        configureScroll()

        setup(findButton, title: L("在文件中查找"), icon: "magnifyingglass",
              identifier: "file-preview-find", action: #selector(openFind), imageOnly: false)
        findButton.toolTip = L("在文件中查找  ⌘F")
        setup(wrapButton, title: L("自动换行"), icon: "text.word.spacing",
              identifier: "file-preview-wrap", action: #selector(toggleWrap), imageOnly: false)
        wrapButton.setButtonType(.pushOnPushOff)
        setup(previousButton, title: L("上一个匹配项"), icon: "chevron.up",
              identifier: "file-preview-find-previous", action: #selector(previousMatch))
        previousButton.toolTip = L("上一个匹配项  ⇧⌘G")
        setup(nextButton, title: L("下一个匹配项"), icon: "chevron.down",
              identifier: "file-preview-find-next", action: #selector(nextMatch))
        nextButton.toolTip = L("下一个匹配项  ⌘G")
        setup(closeFindButton, title: L("关闭文件查找"), icon: "xmark",
              identifier: "file-preview-find-close", action: #selector(closeFind))
        closeFindButton.toolTip = L("关闭文件查找  Esc")

        searchField.delegate = self
        searchField.controlSize = .small
        searchField.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        searchField.placeholderString = L("在文件中查找")
        searchField.setAccessibilityLabel(L("在文件中查找"))
        searchField.setAccessibilityIdentifier("file-preview-find-field")
        searchField.maximumRecents = 0
        searchField.target = self
        searchField.action = #selector(searchSubmitted)
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        findCount.setAccessibilityIdentifier("file-preview-find-count")
        findCount.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        findCount.textColor = .secondaryLabelColor

        findBar.orientation = .horizontal
        findBar.alignment = .centerY
        findBar.spacing = 5
        findBar.edgeInsets = NSEdgeInsets(top: 2, left: 9, bottom: 5, right: 9)
        for view in [searchField, findCount, previousButton, nextButton, closeFindButton] {
            findBar.addArrangedSubview(view)
        }
        findBar.isHidden = true

        let controls = NSStackView(views: [findButton, wrapButton, NSView()])
        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.spacing = 6
        controls.edgeInsets = NSEdgeInsets(top: 4, left: 9, bottom: 3, right: 9)

        let stack = NSStackView(views: [controls, findBar, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            controls.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        findBarWidth = findBar.widthAnchor.constraint(equalTo: stack.widthAnchor)
        textView.onCopy = { [weak self] text in self?.copy(text) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    private func setup(_ button: NSButton, title: String, icon: String,
                       identifier: String, action: Selector, imageOnly: Bool = true) {
        button.title = title
        button.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
        button.imagePosition = imageOnly ? .imageOnly : .imageLeading
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.target = self
        button.action = action
        button.setAccessibilityLabel(title)
        button.setAccessibilityIdentifier(identifier)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    private func configureScroll() {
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
        textView.usesFindPanel = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.drawsBackground = true
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = []
        textView.layoutManager?.allowsNonContiguousLayout = true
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

    func configure(text: String, requestID: UUID, clipboard: ClipboardCopyCenter,
                   reportCopy: @escaping (String, Bool) -> Void, onEscape: @escaping () -> Void) {
        if self.requestID != requestID {
            cancelCopy()
            resetFind(restoreFocus: false)
            searchField.stringValue = ""
            self.requestID = requestID
            self.text = text
            requestInitialFocus()
        }
        self.clipboard = clipboard
        self.reportCopy = reportCopy
        closePreview = onEscape
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            removeKeyMonitor()
            return
        }
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.handleKey(event) == true ? nil : event
            }
        }
        if requestID != nil { requestInitialFocus() }
    }

    private func requestInitialFocus() {
        guard let window else { return }
        let responder = window.firstResponder
        if owns(responder) { return }
        // SwiftUI may still be laying out the newly inserted overlay.
        Task { @MainActor [weak self, weak window, weak responder] in
            guard let self, let window, self.window === window, window.firstResponder === responder,
                  self.requestID != nil else { return }
            if window.makeFirstResponder(self.textView) {
                self.previousResponder = responder
            }
        }
    }

    private func owns(_ responder: NSResponder?) -> Bool {
        if let editor = searchField.currentEditor(), responder === editor { return true }
        return (responder as? NSView)?.isDescendant(of: self) == true
    }

    /// The app already assigns Command-F to host search. Intercept only events
    /// from a focused preview so the host shortcut keeps working everywhere else.
    private func handleKey(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, owns(window.firstResponder) else { return false }
        let editor = window.firstResponder as? NSTextView
        guard editor?.hasMarkedText() != true else { return false }

        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        let character = event.charactersIgnoringModifiers?.lowercased()
        if character == "f", modifiers == .command {
            openFind()
        } else if character == "g", modifiers == .command || modifiers == [.command, .shift] {
            if findBar.isHidden { openFind() }
            else { navigate(forward: !modifiers.contains(.shift)) }
        } else if event.keyCode == 53, modifiers.isEmpty {
            if findBar.isHidden { closePreview?() }
            else { closeFind() }
        } else if [36, 76].contains(event.keyCode), searchField.currentEditor() === editor,
                  !findBar.isHidden, modifiers.isEmpty || modifiers == .shift {
            navigate(forward: !modifiers.contains(.shift))
        } else if character == "c", modifiers == .command, window.firstResponder === textView {
            textView.copy(nil)
        } else {
            return false
        }
        return true
    }

    @objc func openFind() {
        if findBar.isHidden {
            findBar.isHidden = false
            findBarWidth?.isActive = true
            startSearch(searchField.stringValue)
        }
        window?.makeFirstResponder(searchField)
        searchField.selectText(nil)
    }

    @objc func closeFind() { resetFind(restoreFocus: true) }

    private func resetFind(restoreFocus: Bool) {
        let wasVisible = !findBar.isHidden
        if restoreFocus, wasVisible { window?.makeFirstResponder(textView) }
        findBarWidth?.isActive = false
        findBar.isHidden = true
        findTask?.cancel()
        findTask = nil
        findToken = UUID()
        query = nil
        matches = FilePreviewMatches()
        indicate(nil)
    }

    @objc func toggleWrap() {
        scroll.setWraps(!scroll.wraps)
        wrapButton.state = scroll.wraps ? .on : .off
    }

    @objc private func searchSubmitted() {
        startSearch(searchField.stringValue)
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSSearchField, field === searchField,
              !findBar.isHidden, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        startSearch(field.stringValue)
    }

    func startSearch(_ query: String) {
        guard self.query != query else { return }
        self.query = query
        findTask?.cancel()
        findTask = nil
        let token = UUID()
        findToken = token
        matches = FilePreviewMatches()
        indicate(nil)
        updateFindControls(searching: !query.isEmpty)
        guard !query.isEmpty else { return }
        let text = self.text
        findTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let ranges = try? FilePreviewMatches.scan(text, query: query), !Task.isCancelled else { return }
            await self?.showMatches(ranges, token: token)
        }
    }

    private func showMatches(_ ranges: [NSRange], token: UUID) {
        guard token == findToken, !findBar.isHidden else { return }
        findTask = nil
        matches = FilePreviewMatches(ranges: ranges)
        updateFindControls()
        indicate(matches.selected)
    }

    @objc func previousMatch() { navigate(forward: false) }
    @objc func nextMatch() { navigate(forward: true) }

    private func navigate(forward: Bool) {
        matches.move(forward: forward)
        updateFindControls(searching: findTask != nil)
        indicate(matches.selected)
    }

    private func updateFindControls(searching: Bool = false) {
        previousButton.isEnabled = matches.current != nil
        nextButton.isEnabled = matches.current != nil
        if searching { findCount.stringValue = L("正在查找…") }
        else if let current = matches.current {
            findCount.stringValue = L("第 \(current + 1) 项，共 \(matches.ranges.count) 项")
        } else if query?.isEmpty == false {
            findCount.stringValue = L("无匹配项")
        } else {
            findCount.stringValue = ""
        }
    }

    private func indicate(_ range: NSRange?) {
        guard let layout = textView.layoutManager else { return }
        if let indicatedRange {
            layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: indicatedRange)
        }
        indicatedRange = range
        if let range {
            layout.addTemporaryAttribute(.backgroundColor,
                                         value: NSColor.selectedTextBackgroundColor,
                                         forCharacterRange: range)
            textView.scrollRangeToVisible(range)
        }
    }

    private func copy(_ text: String) {
        guard let clipboard, let requestID else { return }
        cancelCopy()
        copyTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            let result = await clipboard.copy(text: text, sourceId: requestID)
            guard let self, !Task.isCancelled, self.requestID == requestID else { return }
            switch result {
            case let .copied(original, redacted):
                self.reportCopy?(L("已复制脱敏后的文本到剪贴板（原文 \(original) 字节 → 脱敏后 \(redacted) 字节）。"), false)
            case let .failed(message):
                self.reportCopy?(message, true)
            case .superseded:
                break
            }
        }
    }

    private func cancelCopy() {
        copyTask?.cancel()
        copyTask = nil
        if let requestID { clipboard?.cancel(sourceId: requestID) }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    func dismantle() {
        removeKeyMonitor()
        let ownedFocus = owns(window?.firstResponder)
        resetFind(restoreFocus: false)
        cancelCopy()
        requestID = nil
        if let window, ownedFocus,
           let previous = previousResponder as? NSView, previous.window === window {
            window.makeFirstResponder(previous)
        }
        previousResponder = nil
    }
}
