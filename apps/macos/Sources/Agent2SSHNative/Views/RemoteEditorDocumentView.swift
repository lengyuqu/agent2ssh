import AppKit

/// The document and its find controls share a native focus boundary, including
/// AppKit's field editor, so Command-F wins over the host search only here.
@MainActor
final class RemoteEditorDocumentView: NSView, NSSearchFieldDelegate {
    let scroll: NSScrollView
    let textView: RemoteEditorTextView
    let searchField = NSSearchField()
    let lineField = NSTextField()
    private let findCount = NSTextField(labelWithString: "")
    private let lineStatus = NSTextField(labelWithString: "")
    private let previousButton = NSButton()
    private let nextButton = NSButton()
    private let findBar: NSStackView
    private var findBarWidth: NSLayoutConstraint?
    private var keyMonitor: Any?
    private var lines: RemoteEditorLineIndex
    private var findTask: Task<Void, Never>?
    private var findGeneration = UUID()
    private var pendingMove: Bool?
    private var query = ""
    private(set) var matches = FilePreviewMatches()
    var findIsOpen: Bool { !findBar.isHidden }

    init(scroll: NSScrollView, textView: RemoteEditorTextView) {
        self.scroll = scroll
        self.textView = textView
        lines = RemoteEditorLineIndex(Self.contents(of: textView))
        findBar = NSStackView()
        super.init(frame: .zero)
        configureFindBar()
        let stack = NSStackView(views: [findBar, scroll])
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
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        findBarWidth = findBar.widthAnchor.constraint(equalTo: stack.widthAnchor)
        textView.onFind = { [weak self] in self?.openFind() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    private func configureFindBar() {
        searchField.placeholderString = L("在文件中查找")
        searchField.setAccessibilityLabel(L("在文件中查找"))
        searchField.setAccessibilityIdentifier("editor-find-field")
        searchField.maximumRecents = 0
        searchField.controlSize = .small
        searchField.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        searchField.delegate = self
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        configureLabel(findCount, identifier: "editor-find-count")

        configureButton(previousButton, title: L("上一个匹配项"), icon: "chevron.up",
                        help: L("上一个匹配项  ⇧⌘G"), identifier: "editor-find-previous", action: #selector(previous))
        configureButton(nextButton, title: L("下一个匹配项"), icon: "chevron.down",
                        help: L("下一个匹配项  ⌘G"), identifier: "editor-find-next", action: #selector(next))
        let close = NSButton()
        configureButton(close, title: L("关闭文件查找"), icon: "xmark", help: L("关闭文件查找  Esc"),
                        identifier: "editor-find-close", action: #selector(closeFind))
        let searchRow = NSStackView(views: [searchField, findCount, previousButton, nextButton, close])
        searchRow.alignment = .centerY
        searchRow.spacing = 5

        lineField.placeholderString = L("行号")
        lineField.setAccessibilityLabel(L("行号"))
        lineField.setAccessibilityIdentifier("editor-go-to-line-field")
        lineField.controlSize = .small
        lineField.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        lineField.delegate = self
        lineField.widthAnchor.constraint(equalToConstant: 66).isActive = true
        let jump = NSButton(title: L("跳转到行"), target: self, action: #selector(goToLine))
        jump.controlSize = .small
        jump.bezelStyle = .rounded
        jump.setAccessibilityIdentifier("editor-go-to-line")
        configureLabel(lineStatus, identifier: "editor-find-scope")
        lineStatus.lineBreakMode = .byTruncatingTail
        lineStatus.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let lineRow = NSStackView(views: [lineField, jump, lineStatus, NSView()])
        lineRow.alignment = .centerY
        lineRow.spacing = 5

        findBar.orientation = .vertical
        findBar.alignment = .leading
        findBar.spacing = 4
        findBar.edgeInsets = NSEdgeInsets(top: 3, left: 10, bottom: 5, right: 10)
        findBar.addArrangedSubview(searchRow)
        findBar.addArrangedSubview(lineRow)
        let horizontalInsets = findBar.edgeInsets.left + findBar.edgeInsets.right
        searchRow.widthAnchor.constraint(equalTo: findBar.widthAnchor, constant: -horizontalInsets).isActive = true
        lineRow.widthAnchor.constraint(equalTo: findBar.widthAnchor, constant: -horizontalInsets).isActive = true
        findBar.setAccessibilityIdentifier("editor-find-bar")
        findBar.isHidden = true
        updateCount()
        resetLineStatus()
    }

    private func configureLabel(_ label: NSTextField, identifier: String) {
        label.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        label.textColor = .secondaryLabelColor
        label.setAccessibilityIdentifier(identifier)
    }

    private func configureButton(_ button: NSButton, title: String, icon: String, help: String,
                                 identifier: String, action: Selector) {
        button.title = title
        button.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
        button.imagePosition = .imageOnly
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.toolTip = help
        button.target = self
        button.action = action
        button.setAccessibilityLabel(title)
        button.setAccessibilityIdentifier(identifier)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            removeKeyMonitor()
        } else if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.handleKey(event) == true ? nil : event
            }
        }
    }

    private func owns(_ responder: NSResponder?) -> Bool {
        guard let responder else { return false }
        if searchField.currentEditor() === responder || lineField.currentEditor() === responder { return true }
        return (responder as? NSView)?.isDescendant(of: self) == true
    }

    func handleKey(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, window.attachedSheet == nil,
              !isHiddenOrHasHiddenAncestor, let responder = window.firstResponder, owns(responder) else { return false }
        let modifiers = event.modifierFlags.intersection(NativeKeyboardInput.editingModifiers)
        let character = event.charactersIgnoringModifiers?.lowercased()
        let inSearch = searchField.currentEditor() === responder
        let inLine = lineField.currentEditor() === responder
        let open = character == "f" && modifiers == .command
        let move = character == "g" && (modifiers == .command || modifiers == [.command, .shift])
        let escape = event.keyCode == 53 && modifiers.isEmpty
        let submit = findIsOpen && [36, 76].contains(event.keyCode) &&
            ((inSearch && (modifiers.isEmpty || modifiers == .shift)) || (inLine && modifiers.isEmpty))
        guard open || move || escape || submit else { return false }
        if NativeKeyboardInput.hasMarkedText(responder), let input = responder as? NSTextView {
            input.keyDown(with: event)
        } else if open {
            openFind()
        } else if move {
            navigate(forward: !modifiers.contains(.shift))
        } else if escape {
            if !event.isARepeat {
                if findIsOpen { closeFind() } else { textView.onEscape?() }
            }
        } else if inLine {
            goToLine()
        } else {
            navigate(forward: !modifiers.contains(.shift))
        }
        return true
    }

    func openFind() {
        if !findIsOpen {
            findBar.isHidden = false
            findBarWidth?.isActive = true
            resetLineStatus()
            updateQuery(searchField.stringValue)
        }
        window?.makeFirstResponder(searchField)
        searchField.selectText(nil)
    }

    @objc func closeFind() {
        guard findIsOpen else { return }
        if owns(window?.firstResponder) { window?.makeFirstResponder(textView) }
        findBarWidth?.isActive = false
        findBar.isHidden = true
        textView.showFindIndicator(for: NSRange(location: 0, length: 0))
        cancelSearch()
        query = ""
        updateCount()
    }

    private func resetLineStatus() {
        lineStatus.stringValue = L("仅限已加载文本")
        lineStatus.textColor = .secondaryLabelColor
    }

    @objc func goToLine() {
        guard !NativeKeyboardInput.hasMarkedText(window?.firstResponder) else { return }
        let input = lineField.currentEditor()?.string ?? lineField.stringValue
        guard let line = Int(input.trimmingCharacters(in: .whitespaces)), let location = lines.location(ofLine: line) else {
            lineStatus.stringValue = L("请输入 1 至 \(lines.lineCount) 之间的行号。")
            lineStatus.textColor = .systemOrange
            return
        }
        resetLineStatus()
        let range = NSRange(location: location, length: 0)
        window?.makeFirstResponder(textView)
        textView.setSelectedRange(range)
        textView.scrollRangeToVisible(range)
    }

    private static func contents(of textView: RemoteEditorTextView) -> NSString {
        if let storage = textView.textStorage { return storage.mutableString }
        return textView.string as NSString
    }

    func cursorPosition() -> RemoteEditorPosition {
        lines.position(in: Self.contents(of: textView), at: textView.selectedRange().location)
    }

    func charactersDidChange(in storage: NSTextStorage, range: NSRange, changeInLength delta: Int) {
        lines.applyEdit(in: storage.mutableString, range: range, changeInLength: delta)
        if findIsOpen {
            resetLineStatus()
            restartSearch()
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, findIsOpen else { return }
        if field === searchField, !NativeKeyboardInput.hasMarkedText(searchField.currentEditor()) {
            updateQuery(searchField.currentEditor()?.string ?? searchField.stringValue)
        } else if field === lineField {
            resetLineStatus()
        }
    }

    private func updateQuery(_ input: String) {
        guard !query.utf8.elementsEqual(input.utf8) else { return }
        query = input
        restartSearch()
    }

    private func cancelSearch() {
        findTask?.cancel()
        findTask = nil
        findGeneration = UUID()
        pendingMove = nil
        matches = FilePreviewMatches()
    }

    private func restartSearch() {
        cancelSearch()
        guard findIsOpen, !query.isEmpty else { updateCount(); return }
        let generation = findGeneration
        findTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            self?.scan(generation: generation)
        }
        updateCount()
    }

    private func scan(generation: UUID) {
        guard generation == findGeneration, findIsOpen else { return }
        let text = textView.string
        let input = query
        findTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let ranges = try? FilePreviewMatches.scan(text, query: input), !Task.isCancelled else { return }
            await self?.finishSearch(ranges, generation: generation)
        }
    }

    private func finishSearch(_ ranges: [NSRange], generation: UUID) {
        guard generation == findGeneration, findIsOpen else { return }
        findTask = nil
        matches = FilePreviewMatches(ranges: ranges)
        if pendingMove == false { matches.move(forward: false) }
        let shouldReveal = pendingMove != nil || searchField.currentEditor() != nil
        pendingMove = nil
        updateCount()
        if shouldReveal { revealMatch() }
    }

    @objc private func previous() { navigate(forward: false) }
    @objc private func next() { navigate(forward: true) }

    private func navigate(forward: Bool) {
        if !findIsOpen { openFind() }
        if findTask != nil {
            pendingMove = forward
            return
        }
        matches.move(forward: forward)
        updateCount()
        revealMatch()
    }

    private func revealMatch() {
        guard owns(window?.firstResponder), !NativeKeyboardInput.hasMarkedText(window?.firstResponder),
              let range = matches.selected else { return }
        textView.scrollRangeToVisible(range)
        textView.showFindIndicator(for: range)
    }

    private func updateCount() {
        previousButton.isEnabled = matches.current != nil
        nextButton.isEnabled = matches.current != nil
        if findTask != nil { findCount.stringValue = L("正在查找…") }
        else if let current = matches.current {
            findCount.stringValue = L("第 \(current + 1) 项，共 \(matches.ranges.count) 项")
        } else {
            findCount.stringValue = query.isEmpty ? "" : L("无匹配项")
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    func waitForSearchForTest() async {
        while let search = findTask { await search.value }
    }

    func dismantle() {
        removeKeyMonitor()
        cancelSearch()
        textView.onFind = nil
    }
}
