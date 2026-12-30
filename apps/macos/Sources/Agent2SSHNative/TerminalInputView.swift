import AppKit
import GhosttyVt

final class TerminalInputView: NSView, @preconcurrency NSTextInputClient {
    let terminal = GhosttyTerminalModel(cols: 80, rows: 24, trackCommands: true)
    var sendUserInput: (Data) -> Void = { _ in }
    var sendTerminalReply: (Data) -> Void = { _ in }
    var sendUserControl: ((Data) -> Void)?
    var sendUserPaste: (([Data]) -> Bool)?
    var resizePTY: (Int, Int) -> Void = { _, _ in }
    var pasteRefused: () -> Void = {}
    var activatePane: () -> Void = {}
    var commandJournalChanged: () -> Void = {}
    var requestCommandPanel: (TerminalCommandPanelMode, UUID?) -> Bool = { _, _ in false }
    let credentialActions = TerminalCredentialActions()
    private var credentialKeys: Set<UInt16> = []
    @MainActor private final class CredentialMenuPick: NSObject {
        let choice: TerminalCredentialActions.Choice
        let kind: TerminalCredentialKind
        weak var window: NSWindow?
        weak var responder: NSResponder?

        init(_ choice: TerminalCredentialActions.Choice, _ kind: TerminalCredentialKind, window: NSWindow) {
            self.choice = choice
            self.kind = kind
            self.window = window
            self.responder = window.firstResponder
        }
    }
    private var highlightedCommandBlock: UUID?

    func highlightCommandBlock(_ id: UUID?) {
        highlightedCommandBlock = id
        needsDisplay = true
    }

    func locateCommandBlock(_ id: UUID) -> Bool {
        guard terminal.locateCommandBlock(id) else { return false }
        highlightCommandBlock(id)
        refresh()
        return true
    }

    @discardableResult
    func toggleCommandFold(_ id: UUID) -> Bool {
        let changed = terminal.toggleCommandFold(id)
        refresh()
        commandJournalChanged()
        return changed
    }

    func copyCommandBlock(_ id: UUID, image: Bool, imagePasteboard: NSPasteboard? = nil) async -> ClipboardCopyResult {
        guard let text = terminal.commandBlockText(id), !text.isEmpty else {
            return .failed(L("命令块内容已超出滚屏范围或复制上限。"))
        }
        guard let center = copyCenter else {
            return .failed(L("复制脱敏服务不可用，未写入剪贴板；原有剪贴板内容保持不变。"))
        }
        let writer: ((String) -> Bool)? = image ? { [weak self] redacted in
            self?.writeCommandImage(redacted, pasteboard: imagePasteboard ?? .general) ?? false
        } : nil
        return await center.copy(text: text, sourceId: instanceId, writer: writer)
    }

    private func writeCommandImage(_ text: String, pasteboard: NSPasteboard) -> Bool {
        // Only the redacted text enters the image. Let Ghostty wrap it with
        // the same tab stops and wide-cell rules as the interactive pane.
        let width = min(CGFloat(1024), max(280, bounds.width))
        let columns = Int((width - 32) / cellWidth)
        let maxRows = Int((4096 - 32) / cellHeight)
        let model = GhosttyTerminalModel(cols: UInt16(columns), rows: UInt16(maxRows))
        let plain = text.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
        }
        model.feed(String(plain).replacingOccurrences(of: "\n", with: "\r\n"))
        let rows = Int(model.value(GHOSTTY_TERMINAL_DATA_CURSOR_Y, UInt16(0))) + 1
        let scrollbar = model.value(GHOSTTY_TERMINAL_DATA_SCROLLBAR, GhosttyTerminalScrollbar())
        guard scrollbar.total <= maxRows else { return false }
        let frame = model.frame()
        let renderer = TerminalRenderer(metrics: metrics, palette: palette, origin: NSPoint(x: 16, y: 16))
        let height = CGFloat(rows) * cellHeight + 32
        let image = NSImage(size: NSSize(width: width, height: height), flipped: true) { rect in
            renderer.palette.backgroundNSColor.setFill()
            rect.fill()
            renderer.draw(frame, in: rect)
            return true
        }
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { return false }
        pasteboard.clearContents()
        return pasteboard.setData(png, forType: .png)
    }
    /// Carries selected terminal text into the execution window as a draft,
    /// without executing it. Set by the workspace that owns the session.
    var runSelection: ((String) -> Void)?
    /// Copy redaction pipeline and result reporting, wired by the workspace.
    /// Without a center the copy fails closed and never places raw text on the
    /// pasteboard.
    var copyCenter: ClipboardCopyCenter?
    var copyReport: ((String, Bool) -> Void)?
    var clipboardWindowLost: () -> Void = {}
    /// Identity of this terminal instance for clipboard request freezing.
    let instanceId = UUID()
    /// Terminal highlight rules (client-side rendering only). Never alters the
    /// VT output bytes or selection/copy text.
    var highlightRules: [HighlightRule] = [] {
        didSet {
            compiledHighlights = TerminalHighlightMatcher.compile(highlightRules)
            refresh()
        }
    }
    private var compiledHighlights: [CompiledHighlightRule] = []
    private(set) var terminalDimensions = (cols: 80, rows: 24)
    private var frameData: TerminalFrame?
    private var preedit = NSAttributedString(string: "")
    private var preeditSelection = NSRange(location: 0, length: 0)
    private var activatedSource: NSTextInputSourceIdentifier?
    private var keyEvent: NSEvent?
    private var pressedKeys: Set<UInt16> = []
    private var interpretingComposition = false
    private var reportedFocus = false

    /// Whether this terminal currently owns the window's keyboard focus.
    /// Read before delivering text from a menu, so a snippet never lands in a
    /// pane that merely looks active.
    var isFocused: Bool {
        window?.isKeyWindow == true && window?.firstResponder === self
    }

    /// Whether this terminal is the window's first responder, regardless of
    /// which window happens to be key.
    ///
    /// Menus are the reason this exists: opening one from the toolbar does not
    /// move the first responder, but a Settings window can still be the key
    /// window for a moment. Delivery still requires `isFocused` — this is only
    /// for explaining *why* a menu item is disabled, so a transient key-window
    /// change does not read as "click the terminal first".
    var holdsFirstResponder: Bool {
        window?.firstResponder === self
    }
    private var selectionDrag = false
    private var remoteDrag = false
    private var scrollRemainder: CGFloat = 0
    private var magnification = TerminalMagnification()

    /// Font size and color palette follow AppearancePreferences (PM26) and
    /// are re-applied live without touching the SSH session or PTY contents.
    private let appearancePreferences: AppearancePreferences
    private var metrics = TerminalMetrics(size: AppearanceLimits.defaultFontSize)
    private var palette = TerminalPalette.dark
    private var lastPixelWidth: UInt32 = 0
    private var lastPixelHeight: UInt32 = 0
    private var renderer: TerminalRenderer {
        TerminalRenderer(metrics: metrics, palette: palette, origin: NSPoint(x: leftInset, y: inset))
    }
    private var font: NSFont { metrics.regular }
    private var cellWidth: CGFloat { metrics.cellWidth }
    private var cellHeight: CGFloat { metrics.cellHeight }
    private let inset: CGFloat = 8
    private let leftInset: CGFloat = 18

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override convenience init(frame: NSRect) {
        self.init(frame: frame, appearancePreferences: .shared)
    }

    init(frame: NSRect, appearancePreferences: AppearancePreferences) {
        self.appearancePreferences = appearancePreferences
        super.init(frame: frame)
        let pinch = NSMagnificationGestureRecognizer(target: self, action: #selector(handleMagnification))
        pinch.delaysPrimaryMouseButtonEvents = false
        pinch.delaysSecondaryMouseButtonEvents = false
        pinch.delaysOtherMouseButtonEvents = false
        pinch.delaysKeyEvents = false
        addGestureRecognizer(pinch)
        clipsToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.textArea)
        setAccessibilityLabel(L("SSH 终端"))
        setAccessibilityIdentifier("terminal")
        NotificationCenter.default.addObserver(self, selector: #selector(focusOrSourceChanged),
            name: NSTextInputContext.keyboardSelectionDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appearanceDidChange),
            name: .appearancePreferencesChanged, object: appearancePreferences)
        NotificationCenter.default.addObserver(self, selector: #selector(clipboardWindowResigned),
            name: NSApplication.didResignActiveNotification, object: nil)
        applyAppearance()
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func appearanceDidChange() {
        applyAppearance()
    }

    /// Applies the current font size and terminal palette. Changing the size
    /// recomputes the grid and lets the existing WS resize path notify the
    /// remote PTY; the SSH connection and shell are untouched.
    private func applyAppearance() {
        let prefs = appearancePreferences
        let nextPalette = prefs.palette()
        if palette != nextPalette {
            palette = nextPalette
            terminal.setPalette(palette)
        }
        updateMetrics()
        refresh()
    }

    private func updateMetrics() {
        let prefs = appearancePreferences
        let scale = window?.backingScaleFactor ?? 1
        guard metrics.size != prefs.terminalFontSize || metrics.fontID != prefs.terminalFontID ||
              metrics.scale != scale else { return }
        metrics = prefs.terminalMetrics(scale: scale)
        updateSize()
    }

    func feed(_ data: Data, offerClipboard: ((String) -> Void)? = nil) {
        terminal.feed(data, offerClipboard: offerClipboard)
        flushReplies()
        commandJournalChanged()
        refresh()
    }

    private func flushReplies() {
        for bytes in terminal.takeWrites() { sendTerminalReply(bytes) }
    }

    func visibleText(includeFolds: Bool = false) -> String {
        let frame = snapshot()
        return frame.grid.enumerated().map { index, row in
            let text = row.map { cell in
                if cell.width == GHOSTTY_CELL_WIDE_SPACER_TAIL { return "" }
                return cell.text.isEmpty ? " " : cell.text
            }.joined().trimmingCharacters(in: .whitespaces)
            if includeFolds, let marker = frame.commandRanges.first(where: { $0.headerRow == index }),
               case let .folded(hiddenRows) = marker.foldState {
                return text + "  " + foldedLabel(hiddenRows)
            }
            return text
        }.joined(separator: "\n")
    }

    override func accessibilityValue() -> Any? { visibleText(includeFolds: true) }

    override func layout() {
        super.layout()
        updateSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateMetrics()
        refresh()
    }

    private func updateSize() {
        guard bounds.width >= leftInset + inset + cellWidth, bounds.height >= inset * 2 + cellHeight else { return }
        let cols = UInt16(clamping: Int((bounds.width - leftInset - inset) / cellWidth))
        let rows = UInt16(clamping: Int((bounds.height - 2 * inset) / cellHeight))
        let dimensions = (Int(cols), Int(rows))
        guard terminalDimensions != dimensions || lastPixelWidth != metrics.pixelWidth ||
                lastPixelHeight != metrics.pixelHeight else { return }
        lastPixelWidth = metrics.pixelWidth
        lastPixelHeight = metrics.pixelHeight
        terminal.resize(cols: cols, rows: rows, cellWidth: metrics.pixelWidth, cellHeight: metrics.pixelHeight)
        if terminalDimensions != dimensions {
            terminalDimensions = dimensions
            resizePTY(dimensions.0, dimensions.1)
        }
        flushReplies()
        commandJournalChanged()
        refresh()
    }

    private func refresh() {
        frameData = nil
        needsDisplay = true
        inputContext?.invalidateCharacterCoordinates()
    }

    private func snapshot() -> TerminalFrame {
        if let frameData { return frameData }
        let next = terminal.frame()
        frameData = next
        return next
    }

    private func box(x: Int, y: Int) -> NSRect {
        renderer.box(x: x, y: y)
    }

    private func cursorBox(_ frame: TerminalFrame) -> NSRect {
        box(x: frame.cursorX, y: frame.cursorY)
    }

    override func draw(_ dirtyRect: NSRect) {
        let damage = dirtyRect.intersection(bounds)
        guard !damage.isEmpty else { return }
        // NSViewRepresentable can dirty coordinates outside the terminal
        // while SwiftUI lays out the header and navigation around it.
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        bounds.clip()
        let frame = snapshot()
        let defaultBackground = palette.backgroundNSColor
        let defaultForeground = palette.foregroundNSColor
        defaultBackground.setFill()
        damage.fill()

        for range in frame.commandRanges {
            let selected = range.id == highlightedCommandBlock
            let color = selected ? NSColor.controlAccentColor : palette.foregroundNSColor.withAlphaComponent(0.35)
            color.setFill()
            let y = inset + CGFloat(range.firstRow) * cellHeight
            NSRect(x: 2, y: y + 1, width: selected ? 4 : 2,
                   height: max(2, CGFloat(range.lastRow - range.firstRow + 1) * cellHeight - 2)).fill()
            if let row = range.headerRow, let state = range.foldState {
                drawFoldChevron(state, row: row, color: selected ? color : palette.foregroundNSColor)
            }
        }

        renderer.draw(frame, in: damage, highlights: compiledHighlights)

        for marker in frame.commandRanges {
            if let row = marker.headerRow, case let .folded(hiddenRows) = marker.foldState {
                drawFoldLabel(hiddenRows, row: row, cells: frame.grid[row])
            }
        }

        let cursor = cursorBox(frame)
        if frame.cursorInViewport && frame.cursorVisible {
            let color = frame.cursorColor.map(NSColor.init(terminalRGB:)) ?? palette.cursorNSColor
            color.setFill()
            if window?.isKeyWindow == true && window?.firstResponder === self {
                switch frame.cursorStyle {
                case GHOSTTY_CURSOR_STYLE_BAR:
                    NSRect(x: cursor.minX, y: cursor.minY, width: 2, height: cursor.height).fill()
                case GHOSTTY_CURSOR_STYLE_UNDERLINE:
                    NSRect(x: cursor.minX, y: cursor.maxY - 2, width: cursor.width, height: 2).fill()
                case GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW:
                    color.setStroke()
                    NSBezierPath(rect: cursor.insetBy(dx: 0.5, dy: 0.5)).stroke()
                default:
                    color.withAlphaComponent(0.46).setFill()
                    cursor.fill()
                }
            } else {
                color.setStroke()
                NSBezierPath(rect: cursor.insetBy(dx: 0.5, dy: 0.5)).stroke()
            }
        }

        if hasMarkedText() && frame.cursorInViewport {
            let overlay = NSMutableAttributedString(string: preedit.string, attributes: [
                .font: font, .foregroundColor: defaultForeground,
                .backgroundColor: defaultBackground,
                .underlineStyle: NSUnderlineStyle.single.rawValue
            ])
            if preeditSelection.location < overlay.length {
                let range = NSIntersectionRange(preeditSelection, NSRange(location: 0, length: overlay.length))
                overlay.addAttributes([.backgroundColor: palette.selectionBackgroundNSColor,
                                       .foregroundColor: palette.selectionForegroundNSColor], range: range)
            }
            let y = cursor.minY + metrics.baseline - font.ascender
            overlay.draw(at: NSPoint(x: cursor.minX, y: y))
        }
    }

    private func foldedLabel(_ rows: Int) -> String { L("已折叠 \(rows) 行") }

    private func drawFoldChevron(_ state: TerminalCommandFoldState, row: Int, color: NSColor) {
        let center = box(x: 0, y: row).midY
        let path = NSBezierPath()
        switch state {
        case .expanded:
            path.move(to: NSPoint(x: 7, y: center - 2))
            path.line(to: NSPoint(x: 11, y: center + 2))
            path.line(to: NSPoint(x: 15, y: center - 2))
        case .folded:
            path.move(to: NSPoint(x: 9, y: center - 4))
            path.line(to: NSPoint(x: 13, y: center))
            path.line(to: NSPoint(x: 9, y: center + 4))
        }
        path.lineWidth = 1.5
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        color.setStroke()
        path.stroke()
    }

    private func drawFoldLabel(_ count: Int, row: Int, cells: [TerminalCell]) {
        let last = cells.lastIndex { !$0.text.isEmpty || $0.background != nil ||
            $0.width == GHOSTTY_CELL_WIDE_SPACER_TAIL } ?? -1
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: palette.foregroundNSColor
        ]
        let title = NSAttributedString(string: foldedLabel(count), attributes: attributes)
        let size = title.size()
        let x = box(x: last + 1, y: row).minX + 8
        guard x + size.width + 12 <= bounds.width - inset else { return }
        let y = box(x: 0, y: row).minY + metrics.baseline - font.ascender
        let rect = NSRect(x: x, y: y, width: size.width + 12, height: size.height)
        palette.foregroundNSColor.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
        title.draw(at: NSPoint(x: x + 6, y: y))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        credentialActions.invalidate()
        credentialActions.cancelMissing()
        magnification = TerminalMagnification()
        clipboardWindowResigned()
        updateMetrics()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            center.addObserver(self, selector: #selector(focusOrSourceChanged),
                               name: NSWindow.didBecomeKeyNotification, object: window)
            center.addObserver(self, selector: #selector(windowDidResignKey),
                               name: NSWindow.didResignKeyNotification, object: window)
        }
        focusOrSourceChanged()
        needsLayout = true
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        DispatchQueue.main.async { [weak self] in
            guard let self, window?.firstResponder === self else { return }
            activatePane()
        }
        focusOrSourceChanged()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        magnification = TerminalMagnification()
        terminal.discardClipboardOSC()
        if hasMarkedText() { inputContext?.discardMarkedText() }
        unmarkText()
        activatedSource = nil
        pressedKeys.removeAll()
        credentialKeys.removeAll()
        credentialActions.invalidate()
        focusOrSourceChanged()
        return true
    }

    @objc private func clipboardWindowResigned() {
        terminal.discardClipboardOSC()
        clipboardWindowLost()
    }

    @objc private func windowDidResignKey() {
        credentialKeys.removeAll()
        credentialActions.invalidate()
        credentialActions.cancelMissing()
        magnification = TerminalMagnification()
        clipboardWindowResigned()
        focusOrSourceChanged()
    }

    @objc private func focusOrSourceChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let focused = window?.isKeyWindow == true && window?.firstResponder === self
            ConsoleMenuWindowFocus.shared.updateTerminalAvailability()
            if focused != reportedFocus {
                reportedFocus = focused
                let report = terminal.focusReport(focused: focused)
                // A focus-loss report must reach the old pane after the tab
                // has marked it invisible. It is a terminal protocol reply.
                if !report.isEmpty { sendTerminalReply(report) }
                needsDisplay = true
            }
            // Some IMEs retain their prior keyboard context after a SwiftUI
            // focus or OS input-source change until AppKit activates it again.
            guard focused, !hasMarkedText(), let context = inputContext,
                  let source = context.selectedKeyboardInputSource, source != activatedSource else { return }
            activatedSource = source
            context.deactivate()
            context.activate()
        }
    }

    override func mouseDown(with event: NSEvent) {
        activatePane()
        window?.makeFirstResponder(self)
        selectionDrag = false
        remoteDrag = terminal.forwardsMouse && !event.modifierFlags.contains(.shift)
        if remoteDrag {
            sendMouse(event, action: GHOSTTY_MOUSE_ACTION_PRESS, button: GHOSTTY_MOUSE_BUTTON_LEFT)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        if point.x >= 0, point.x < leftInset, point.y >= inset,
           !event.modifierFlags.contains(.shift) {
            let row = Int((point.y - inset) / cellHeight)
            let ranges = snapshot().commandRanges
            if point.x >= 6, let header = ranges.last(where: { $0.headerRow == row && $0.foldState != nil }),
               toggleCommandFold(header.id) { return }
            if let block = ranges.last(where: { $0.firstRow <= row && row <= $0.lastRow }),
               requestCommandPanel(.blocks, block.id) {
                highlightCommandBlock(block.id)
                return
            }
        }
        selectionDrag = true
        select(with: event, type: GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_PRESS)
    }

    override func mouseDragged(with event: NSEvent) {
        if remoteDrag {
            if terminal.forwardsMouse {
                sendMouse(event, action: GHOSTTY_MOUSE_ACTION_MOTION, button: GHOSTTY_MOUSE_BUTTON_LEFT)
            }
            return
        }
        guard selectionDrag else { return }
        let point = convert(event.locationInWindow, from: nil)
        if point.y < inset {
            terminal.scroll(lines: -1)
            refresh()
        }
        if point.y > bounds.maxY - inset {
            terminal.scroll(lines: 1)
            refresh()
        }
        select(with: event, type: GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_DRAG)
    }

    override func mouseUp(with event: NSEvent) {
        if remoteDrag {
            remoteDrag = false
            sendMouse(event, action: GHOSTTY_MOUSE_ACTION_RELEASE, button: GHOSTTY_MOUSE_BUTTON_LEFT)
            return
        }
        guard selectionDrag else { return }
        selectionDrag = false
        select(with: event, type: GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_RELEASE)
    }

    private func sendMouse(_ event: NSEvent, action: GhosttyMouseAction, button: GhosttyMouseButton) {
        let point = convert(event.locationInWindow, from: nil)
        let scale = metrics.scale
        var size = GhosttyMouseEncoderSize()
        ghostty_sized_init(&size, MemoryLayout<GhosttyMouseEncoderSize>.size)
        size.screen_width = UInt32(bounds.width * scale)
        size.screen_height = UInt32(bounds.height * scale)
        size.cell_width = metrics.pixelWidth
        size.cell_height = metrics.pixelHeight
        size.padding_left = UInt32(leftInset * scale)
        size.padding_top = UInt32(inset * scale)
        size.padding_right = size.screen_width - min(size.screen_width,
            size.padding_left + UInt32(terminalDimensions.cols) * size.cell_width)
        size.padding_bottom = size.screen_height - min(size.screen_height,
            size.padding_top + UInt32(terminalDimensions.rows) * size.cell_height)
        var modifiers: GhosttyMods = 0
        if event.modifierFlags.contains(.shift) { modifiers |= 1 }
        if event.modifierFlags.contains(.control) { modifiers |= 2 }
        if event.modifierFlags.contains(.option) { modifiers |= 4 }
        let report = terminal.mouse(action: action, button: button,
            position: .init(x: Float(point.x * scale), y: Float(point.y * scale)),
            geometry: size, modifiers: modifiers, buttonPressed: remoteDrag)
        if !report.isEmpty { (sendUserControl ?? sendUserInput)(report) }
    }

    /// Both selection and OSC 8 hit testing use the post-fold screen mapping.
    func screenPoint(at location: NSPoint, clamp: Bool = false) -> GhosttyPointCoordinate? {
        let rows = snapshot().screenRows
        guard !rows.isEmpty else { return nil }
        let col = Int(floor((location.x - leftInset) / cellWidth))
        let row = Int(floor((location.y - inset) / cellHeight))
        if !clamp && (!rows.indices.contains(row) || col < 0 || col >= terminalDimensions.cols) { return nil }
        let x = min(max(0, col), terminalDimensions.cols - 1)
        let y = min(max(0, row), rows.count - 1)
        return .init(x: UInt16(x), y: UInt32(rows[y]))
    }

    private func select(with event: NSEvent, type: GhosttySelectionGestureEventType) {
        let location = convert(event.locationInWindow, from: nil)
        guard let point = screenPoint(at: location, clamp: true) else { return }
        let scale = metrics.scale
        terminal.selectionEvent(type, at: point,
            space: GHOSTTY_POINT_TAG_SCREEN, x: Double(location.x * scale), y: Double(location.y * scale),
            geometry: .init(columns: UInt32(terminalDimensions.cols),
                cell_width: metrics.pixelWidth, padding_left: UInt32(leftInset * scale),
                screen_height: UInt32(max(1, bounds.height * scale))),
            timestamp: UInt64(event.timestamp * 1_000_000_000),
            repeatInterval: UInt64(NSEvent.doubleClickInterval * 1_000_000_000))
        refresh()
    }

    var canZoomTerminal: Bool {
        isFocused && !isHiddenOrHasHiddenAncestor && window?.attachedSheet == nil && !isComposing
    }

    @discardableResult
    func zoomTerminal(_ action: TerminalZoomAction) -> Bool {
        guard canZoomTerminal else { return false }
        magnification = TerminalMagnification()
        appearancePreferences.applyTerminalZoom(action)
        return true
    }

    @objc private func handleMagnification(_ gesture: NSMagnificationGestureRecognizer) {
        applyTerminalMagnification(gesture.magnification, state: gesture.state)
    }

    func applyTerminalMagnification(_ value: CGFloat, state: NSGestureRecognizer.State) {
        guard canZoomTerminal else {
            magnification = TerminalMagnification()
            return
        }
        let size = appearancePreferences.terminalFontSize
        if let next = magnification.fontSize(for: value, state: state, currentSize: size) {
            appearancePreferences.setTerminalFontSize(next)
        }
    }

    private func handleTerminalZoomKey(_ event: NSEvent) -> Bool {
        guard let action = TerminalZoomAction(keyEvent: event) else { return false }
        return zoomTerminal(action)
    }

    override func scrollWheel(with event: NSEvent) {
        let ticks = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / cellHeight : event.scrollingDeltaY
        scrollRemainder += ticks
        let lines = Int(scrollRemainder)
        guard lines != 0 else { return }
        scrollRemainder -= CGFloat(lines)
        if terminal.forwardsMouse && !event.modifierFlags.contains(.shift) {
            let button = lines > 0 ? GHOSTTY_MOUSE_BUTTON_FOUR : GHOSTTY_MOUSE_BUTTON_FIVE
            for _ in 0..<abs(lines) { sendMouse(event, action: GHOSTTY_MOUSE_ACTION_PRESS, button: button) }
        } else {
            terminal.scroll(lines: -lines)
            refresh()
        }
    }

    override func selectAll(_ sender: Any?) {
        terminal.selectAll()
        refresh()
    }

    /// The single terminal copy entry point: menu bar Edit → Copy and ⌘C
    /// (`performKeyEquivalent`) and the context menu's 复制 item all reach this
    /// method. The selection text and this view's identity are frozen before
    /// the asynchronous `/redact/clipboard` call; the pasteboard is written
    /// only after a successful redaction, and only if this request is still
    /// the latest one and this pane is still open.
    @objc func copy(_ sender: Any?) {
        guard let text = terminal.copySelection() else { return }
        guard let center = copyCenter else {
            copyReport?(L("复制脱敏服务不可用，未写入剪贴板；原有剪贴板内容保持不变。"), true)
            return
        }
        let source = instanceId
        Task { @MainActor [weak self] in
            let result = await center.copy(text: text, sourceId: source)
            guard let self else { return }
            switch result {
            case .copied(let original, let redacted):
                self.copyReport?(L("已复制脱敏后的文本到剪贴板（原文 \(original) 字节 → 脱敏后 \(redacted) 字节）。"), false)
            case .superseded:
                break
            case .failed(let message):
                self.copyReport?(message, true)
            }
        }
    }

    /// A pane closing abandons its in-flight copy so a late reply cannot
    /// overwrite the clipboard after the pane is gone.
    func cancelPendingCopy() {
        copyCenter?.cancel(sourceId: instanceId)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let selected = terminal.copySelection()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !selected.isEmpty {
            let copyItem = NSMenuItem(title: L("复制"), action: #selector(copy(_:)), keyEquivalent: "")
            copyItem.target = self
            menu.addItem(copyItem)
            let executeItem = NSMenuItem(title: L("在「执行命令」中预填所选文本…"),
                                         action: #selector(prefillExecution(_:)), keyEquivalent: "")
            executeItem.target = self
            menu.addItem(executeItem)
            menu.addItem(.separator())
        }
        let pasteItem = NSMenuItem(title: L("粘贴"), action: #selector(paste(_:)), keyEquivalent: "")
        pasteItem.target = self
        menu.addItem(pasteItem)
        menu.addItem(credentialMenu())
        let selectAllItem = NSMenuItem(title: L("全选"), action: #selector(selectAll(_:)), keyEquivalent: "")
        selectAllItem.target = self
        menu.addItem(selectAllItem)
        menu.addItem(.separator())
        let point = convert(event.locationInWindow, from: nil)
        let row = Int(floor((point.y - inset) / cellHeight))
        if let block = snapshot().commandRanges.last(where: {
            $0.firstRow <= row && row <= $0.lastRow && $0.foldState != nil
        }), let state = block.foldState {
            let item = NSMenuItem(title: state == .expanded ? L("折叠终端输出") : L("展开终端输出"),
                                  action: #selector(toggleCommandFoldFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = block.id
            menu.addItem(item)
        }
        let blocks = NSMenuItem(title: L("命令块"), action: #selector(openBlocks(_:)), keyEquivalent: "")
        blocks.target = self
        menu.addItem(blocks)
        let history = NSMenuItem(title: L("搜索命令历史"), action: #selector(openHistory(_:)), keyEquivalent: "")
        history.target = self
        menu.addItem(history)
        return menu
    }

    func credentialMenu() -> NSMenuItem {
        let item = NSMenuItem(title: L("使用已保存的密码"), action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let availability = credentialActions.availability
        let choice = credentialActions.prepare()
        if case .ready(let binding) = availability, choice != nil {
            submenu.addItem(withTitle: "\(binding.host) · \(binding.login)", action: nil, keyEquivalent: "").isEnabled = false
            submenu.addItem(withTitle: L("仅在确认当前终端正等待该账户密码时使用。"),
                            action: nil, keyEquivalent: "").isEnabled = false
        } else {
            submenu.addItem(withTitle: availability.message ?? L("当前窗格状态不允许发送密码。"),
                            action: nil, keyEquivalent: "").isEnabled = false
        }
        for kind in [TerminalCredentialKind.loginPassword, .suPassword] {
            let entry = NSMenuItem(title: kind.title, action: #selector(selectCredentialFromMenu(_:)), keyEquivalent: "")
            entry.target = self
            if let choice, let window {
                entry.representedObject = CredentialMenuPick(choice, kind, window: window)
            } else {
                entry.isEnabled = false
            }
            submenu.addItem(entry)
        }
        item.submenu = submenu
        return item
    }

    @objc private func selectCredentialFromMenu(_ item: NSMenuItem) {
        guard let pick = item.representedObject as? CredentialMenuPick,
              let window, pick.window === window, pick.responder === window.firstResponder else {
            credentialActions.invalidate()
            credentialActions.show(TerminalCredentialReceipt.stale.message)
            return
        }
        credentialActions.submit(pick.choice, kind: pick.kind)
    }

    private func handleCredentialKey(_ event: NSEvent) -> Bool {
        guard isFocused, let kind = TerminalCredentialKind.shortcut(event),
              credentialActions.allowsGesture() else { return false }
        if event.isARepeat { return credentialKeys.contains(event.keyCode) }
        guard let choice = credentialActions.prepare() else { return false }
        credentialKeys.insert(event.keyCode)
        credentialActions.submit(choice, kind: kind)
        return true
    }

    @objc private func toggleCommandFoldFromMenu(_ item: NSMenuItem) {
        if let id = item.representedObject as? UUID { toggleCommandFold(id) }
    }

    @objc private func openBlocks(_ sender: Any?) {
        activatePane()
        _ = requestCommandPanel(.blocks, nil)
    }

    @objc private func openHistory(_ sender: Any?) {
        activatePane()
        _ = requestCommandPanel(.history, nil)
    }

    private func searchHistory(with event: NSEvent) -> Bool {
        guard holdsFirstResponder, !isComposing, !terminal.mouseTracking,
              terminal.canSearchCommandHistory,
              event.modifierFlags.intersection([.command, .shift, .control, .option]) == .control,
              event.charactersIgnoringModifiers?.lowercased() == "r" else { return false }
        return requestCommandPanel(.history, nil)
    }

    @objc private func prefillExecution(_ sender: Any?) {
        guard let text = terminal.copySelection()?
            .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
        runSelection?(text)
    }

    @objc func paste(_ sender: Any?) {
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        pasteText(text)
    }

    func pasteText(_ text: String) {
        // The clipboard path keeps its own error surface: the user pressed ⌘V
        // and there is no other place to report a refusal.
        if deliver(text) == .refused { pasteRefused() }
    }

    /// What the terminal did with a paste request.
    enum PasteResult: Equatable {
        /// Ghostty accepted the text and wrote it; `chunks` is how many blocks
        /// it handed back (1 for a bracketed paste, more if it split).
        case accepted(chunks: Int)
        /// Ghostty refused the paste outright — multi-line text with bracketed
        /// paste off is the usual cause. Zero blocks were written.
        case refused
        /// The complete encoded paste would not fit the outgoing queue.
        case queueRejected
        /// Ghostty accepted it but produced no output at all.
        case empty
    }

    /// Delivers text and reports what actually happened.
    ///
    /// The return value is the point: `pasteText` used to swallow the refusal,
    /// so a caller could not tell "the text is on the remote input line" from
    /// "Ghostty said no and zero bytes left this process". `chunks` is the
    /// observable evidence — a bracketed paste is one block, a refusal is none.
    @discardableResult
    func deliver(_ text: String) -> PasteResult {
        let (result, pasted) = terminal.paste(Data(text.utf8))
        guard result == GHOSTTY_SUCCESS, pasted else { return .refused }
        let writes = terminal.takeWrites()
        guard !writes.isEmpty else { return .empty }
        if let sendUserPaste {
            guard sendUserPaste(writes) else { return .queueRejected }
            terminal.clearSelection()
            terminal.scroll(GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM)
            refresh()
        } else {
            for bytes in writes { emit(bytes) }
        }
        return .accepted(chunks: writes.count)
    }

    /// Whether an input method currently holds uncommitted composition text.
    /// Read before delivering a snippet: committing it mid-composition would
    /// put the text into the preedit rather than the shell.
    var isComposing: Bool { hasMarkedText() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleCredentialKey(event) || handleTerminalZoomKey(event) || searchHistory(with: event) { return true }
        guard window?.firstResponder === self,
              event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command else {
            return super.performKeyEquivalent(with: event)
        }
        let edit: (Any?) -> Void
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "a": edit = selectAll
        case "c": edit = copy
        case "v": edit = paste
        default: return super.performKeyEquivalent(with: event)
        }
        if hasMarkedText() {
            // The window offers key equivalents before keyDown. Give this
            // stroke to AppKit once so the Edit menu cannot intercept it.
            keyDown(with: event)
        } else {
            edit(nil)
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        if handleCredentialKey(event) || handleTerminalZoomKey(event) || searchHistory(with: event) { return }
        keyEvent = event
        interpretingComposition = hasMarkedText()
        defer {
            keyEvent = nil
            interpretingComposition = false
        }
        if inputContext?.handleEvent(event) != true && !interpretingComposition && !hasMarkedText() {
            sendKey(event)
        }
    }

    override func keyUp(with event: NSEvent) {
        if credentialKeys.remove(event.keyCode) != nil { return }
        guard pressedKeys.remove(event.keyCode) != nil, !hasMarkedText() else { return }
        sendKey(event, action: GHOSTTY_KEY_ACTION_RELEASE)
    }

    private func sendKey(_ event: NSEvent, text: String? = nil, action: GhosttyKeyAction? = nil) {
        let data = encodedKey(event, text: text, action: action)
        guard !data.isEmpty else { return }
        if action != GHOSTTY_KEY_ACTION_RELEASE { pressedKeys.insert(event.keyCode) }
        if action == GHOSTTY_KEY_ACTION_RELEASE { (sendUserControl ?? sendUserInput)(data) }
        else { emit(data) }
    }

    private func emit(_ data: Data) {
        guard !data.isEmpty else { return }
        terminal.clearSelection()
        terminal.scroll(GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM)
        sendUserInput(data)
        refresh()
    }

    private func attributed(_ value: Any) -> NSAttributedString {
        value as? NSAttributedString ?? NSAttributedString(string: value as? String ?? "")
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = attributed(string).string
        let wasComposing = interpretingComposition || hasMarkedText()
        unmarkText()
        if !wasComposing, let keyEvent, text == keyEvent.characters {
            sendKey(keyEvent, text: text)
        } else {
            emit(Data(text.utf8))
        }
    }

    override func doCommand(by selector: Selector) {
        if interpretingComposition || hasMarkedText() {
            if selector == #selector(NSResponder.cancelOperation(_:)) { unmarkText() }
            return
        }
        if let keyEvent {
            sendKey(keyEvent)
        } else if selector == #selector(NSResponder.insertNewline(_:)) {
            emit(terminal.key(GHOSTTY_KEY_ENTER))
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if keyEvent != nil { interpretingComposition = true }
        preedit = attributed(string)
        preeditSelection = selectedRange
        ConsoleMenuWindowFocus.shared.updateTerminalAvailability()
        refresh()
    }

    func unmarkText() {
        preedit = NSAttributedString(string: "")
        preeditSelection = NSRange(location: 0, length: 0)
        ConsoleMenuWindowFocus.shared.updateTerminalAvailability()
        refresh()
    }

    func selectedRange() -> NSRange { preeditSelection }
    func markedRange() -> NSRange {
        hasMarkedText() ? NSRange(location: 0, length: preedit.length) : NSRange(location: NSNotFound, length: 0)
    }
    func hasMarkedText() -> Bool { preedit.length > 0 }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [.underlineStyle, .foregroundColor] }

    func attributedSubstring(forProposedRange range: NSRange,
                             actualRange: NSRangePointer?) -> NSAttributedString? {
        guard range.location != NSNotFound else { return nil }
        let overlap = NSIntersectionRange(range, NSRange(location: 0, length: preedit.length))
        guard overlap.length > 0 else { return nil }
        actualRange?.pointee = overlap
        return preedit.attributedSubstring(from: overlap)
    }

    func characterIndex(for point: NSPoint) -> Int { preeditSelection.location }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = range
        guard let window else { return .zero }
        return window.convertToScreen(convert(cursorBox(snapshot()), to: nil))
    }
}
