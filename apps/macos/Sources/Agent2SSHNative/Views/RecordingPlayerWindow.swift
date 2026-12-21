import AppKit
import SwiftUI
import GhosttyVt

// MARK: - Read-only terminal renderer

/// A read-only libghostty-vt view for replaying a recording.
///
/// It shares the same VT model, font metrics and cell painting as the live
/// `TerminalInputView`, but accepts no first responder, no keyboard input, no
/// paste and no mouse selection: there is no SSH connection, no PTY and no
/// path from this view to any remote side.
final class ReplayTerminalView: NSView {
    private var terminal: GhosttyTerminalModel
    private(set) var dimensions: (cols: Int, rows: Int)
    private var frameData: TerminalFrame?

    /// Replay uses the same live appearance preferences as the terminal, but
    /// only for local drawing: it never creates an SSH connection or sends PTY
    /// requests. Font size and palette changes never alter recorded content.
    private var metrics = TerminalMetrics(size: AppearanceLimits.defaultFontSize)
    private var palette = TerminalPalette.dark
    private var font: NSFont { metrics.regular }
    private var boldFont: NSFont { metrics.bold }
    private var cellWidth: CGFloat { metrics.cellWidth }
    private var cellHeight: CGFloat { metrics.cellHeight }
    private let inset: CGFloat = 8

    init(cols: Int, rows: Int) {
        let safeCols = max(1, min(cols, 1000))
        let safeRows = max(1, min(rows, 1000))
        terminal = GhosttyTerminalModel(cols: UInt16(clamping: safeCols),
                                        rows: UInt16(clamping: safeRows))
        dimensions = (safeCols, safeRows)
        super.init(frame: .zero)
        clipsToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(L("录制回放终端（只读）"))
        setAccessibilityIdentifier("recording-replay-terminal")
        NotificationCenter.default.addObserver(self, selector: #selector(appearanceDidChange),
            name: .appearancePreferencesChanged, object: nil)
        applyAppearance()
    }

    required init?(coder: NSCoder) { nil }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func appearanceDidChange() { applyAppearance() }

    private func applyAppearance() {
        let nextMetrics = TerminalMetrics(size: AppearancePreferences.shared.terminalFontSize)
        let nextPalette = AppearancePreferences.shared.palette()
        let metricsChanged = nextMetrics != metrics
        let paletteChanged = nextPalette != palette
        metrics = nextMetrics
        palette = nextPalette
        if paletteChanged {
            terminal.setColors(background: nextPalette.ghosttyBackground,
                               foreground: nextPalette.ghosttyForeground)
        }
        if metricsChanged {
            terminal.resize(cols: UInt16(clamping: dimensions.cols), rows: UInt16(clamping: dimensions.rows),
                            cellWidth: UInt32(cellWidth), cellHeight: UInt32(cellHeight))
        }
        frameData = nil
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }

    func reset(cols: Int, rows: Int) {
        let safeCols = max(1, min(cols, 1000))
        let safeRows = max(1, min(rows, 1000))
        terminal = GhosttyTerminalModel(cols: UInt16(clamping: safeCols),
                                        rows: UInt16(clamping: safeRows))
        dimensions = (safeCols, safeRows)
        frameData = nil
        needsDisplay = true
    }

    func feed(_ data: Data) {
        guard !data.isEmpty else { return }
        terminal.feed(data)
        frameData = nil
        needsDisplay = true
    }

    func resize(cols: Int, rows: Int) {
        let safeCols = max(1, min(cols, 1000))
        let safeRows = max(1, min(rows, 1000))
        terminal.resize(cols: UInt16(clamping: safeCols), rows: UInt16(clamping: safeRows),
                        cellWidth: UInt32(cellWidth), cellHeight: UInt32(cellHeight))
        dimensions = (safeCols, safeRows)
        frameData = nil
        needsDisplay = true
    }

    private func snapshot() -> TerminalFrame {
        if let frameData { return frameData }
        let next = terminal.frame()
        frameData = next
        return next
    }

    /// Visible text of the replayed frame, exposed for assertions and
    /// accessibility.
    var visibleText: String {
        snapshot().grid.map { row in
            row.map { cell in
                if cell.width == GHOSTTY_CELL_WIDE_SPACER_TAIL { return "" }
                return cell.text.isEmpty ? " " : cell.text
            }.joined().trimmingCharacters(in: .whitespaces)
        }.joined(separator: "\n")
    }

    override func accessibilityValue() -> Any? { visibleText }

    private func box(x: Int, y: Int) -> NSRect {
        NSRect(x: inset + CGFloat(x) * cellWidth, y: inset + CGFloat(y) * cellHeight,
               width: cellWidth, height: cellHeight)
    }

    override func draw(_ dirtyRect: NSRect) {
        let damage = dirtyRect.intersection(bounds)
        guard !damage.isEmpty else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        bounds.clip()
        let frame = snapshot()
        let defaultBackground = palette.backgroundNSColor
        let defaultForeground = palette.foregroundNSColor
        defaultBackground.setFill()
        damage.fill()

        for (y, row) in frame.grid.enumerated() {
            let rowRect = box(x: 0, y: y)
            guard rowRect.minY < damage.maxY, rowRect.maxY > damage.minY else { continue }
            for (x, cell) in row.enumerated() {
                let inverse = cell.style & (1 << 4) != 0
                if inverse || cell.background != nil {
                    let background = inverse
                        ? cell.foreground.map(NSColor.init(terminalRGB:)) ?? defaultForeground
                        : cell.background.map(NSColor.init(terminalRGB:)) ?? defaultBackground
                    background.setFill()
                    box(x: x, y: y).fill()
                }
            }
            for (x, cell) in row.enumerated() where !cell.text.isEmpty && cell.style & (1 << 5) == 0 {
                let inverse = cell.style & (1 << 4) != 0
                let cellBackground = inverse ? cell.foreground.map(NSColor.init(terminalRGB:)) ?? defaultForeground
                    : cell.background.map(NSColor.init(terminalRGB:)) ?? defaultBackground
                let rawForeground = inverse
                    ? cell.background.map(NSColor.init(terminalRGB:)) ?? defaultBackground
                    : cell.foreground.map(NSColor.init(terminalRGB:)) ?? defaultForeground
                var foreground = palette.adjustedForeground(rawForeground, against: cellBackground)
                if cell.style & (1 << 2) != 0 { foreground = foreground.withAlphaComponent(0.6) }
                var face = cell.style & 1 != 0 ? boldFont : font
                if cell.style & (1 << 1) != 0 {
                    face = NSFontManager.shared.convert(face, toHaveTrait: .italicFontMask)
                }
                var attributes: [NSAttributedString.Key: Any] = [.font: face, .foregroundColor: foreground]
                let underline = (cell.style >> 8) & 7
                if underline != 0 {
                    attributes[.underlineStyle] = underline == 2
                        ? NSUnderlineStyle.double.rawValue : NSUnderlineStyle.single.rawValue
                }
                if cell.style & (1 << 6) != 0 {
                    attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                }
                var rect = box(x: x, y: y)
                if cell.width == GHOSTTY_CELL_WIDE_WIDE { rect.size.width *= 2 }
                if cell.style & (1 << 7) != 0 {
                    foreground.setFill()
                    NSRect(x: rect.minX, y: rect.minY + 1, width: rect.width, height: 1).fill()
                }
                NSGraphicsContext.saveGraphicsState()
                rect.clip()
                (cell.text as NSString).draw(at: NSPoint(x: rect.minX, y: rect.minY + 1),
                                             withAttributes: attributes)
                NSGraphicsContext.restoreGraphicsState()
            }
        }

        if frame.cursorInViewport && frame.cursorVisible {
            let cursor = box(x: frame.cursorX, y: frame.cursorY)
            let color = palette.cursorNSColor
            color.withAlphaComponent(0.7).setStroke()
            NSBezierPath(rect: cursor.insetBy(dx: 0.5, dy: 0.5)).stroke()
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let ticks = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / cellHeight : event.scrollingDeltaY
        let lines = Int(ticks)
        guard lines != 0 else { return }
        terminal.scroll(lines: -lines)
        frameData = nil
        needsDisplay = true
    }
}

private struct ReplayTerminalRepresentable: NSViewRepresentable {
    let model: RecordingPlayerModel

    func makeNSView(context: Context) -> ReplayTerminalView {
        let cols = model.recording?.width ?? model.info?.width ?? 80
        let rows = model.recording?.height ?? model.info?.height ?? 24
        let view = ReplayTerminalView(cols: cols, rows: rows)
        model.attach(
            onReset: { [weak view] cols, rows in view?.reset(cols: cols, rows: rows) },
            onOutput: { [weak view] text in view?.feed(Data(text.utf8)) },
            onResize: { [weak view] cols, rows in view?.resize(cols: cols, rows: rows) })
        return view
    }

    func updateNSView(_ nsView: ReplayTerminalView, context: Context) {}
}

// MARK: - Player view

struct RecordingPlayerView: View {
    let model: RecordingPlayerModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            controls
        }
        .background(.background)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "film")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.info.map { L("录制回放 · \($0.host)") } ?? L("录制回放"))
                    .font(.headline)
                if let info = model.info {
                    Text("\(info.id) · \(info.createdDisplay) · \(info.durationDisplay) · \(info.sizeDisplay) · \(info.dimensionDisplay)")
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer()
            Text(L("只读回放 · 不建立 SSH 连接"))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("recording-player-readonly")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(.bar)
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .idle, .loading:
            VStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L("正在读取录制…")).font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("recording-player-loading")
        case .failed(let message):
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.largeTitle).foregroundStyle(.orange)
                Text(L("无法回放此录制")).font(.headline)
                Text(message)
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("recording-player-error-message")
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("recording-player-error")
        case .ready:
            if let recording = model.recording, recording.events.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "rectangle.dashed").font(.largeTitle).foregroundStyle(.secondary)
                    Text(L("该录制没有终端输出。")).font(.callout).foregroundStyle(.secondary)
                        .accessibilityIdentifier("recording-player-empty")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ReplayTerminalRepresentable(model: model)
                    .background(Color.black)
            }
        }
    }

    private var controls: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Button {
                    model.togglePlay()
                } label: {
                    Label(model.isPlaying ? L("暂停") : L("播放"),
                          systemImage: model.isPlaying ? "pause.fill" : "play.fill")
                        .frame(minWidth: 56)
                }
                .keyboardShortcut(.space, modifiers: [])
                .disabled(model.phase != .ready || (model.recording?.events.isEmpty == true))
                .accessibilityIdentifier("recording-play-pause")

                Button {
                    model.restart()
                } label: {
                    Label(L("重新播放"), systemImage: "arrow.counterclockwise")
                }
                .disabled(model.phase != .ready || (model.recording?.events.isEmpty == true))
                .accessibilityIdentifier("recording-restart")

                Slider(value: Binding(
                    get: { model.position },
                    set: { model.seek(to: $0) }), in: 0...max(model.duration, 0.001))
                    .disabled(model.phase != .ready || model.duration <= 0)
                    .accessibilityIdentifier("recording-progress")

                Text("\(model.positionDisplay) / \(model.durationDisplay)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("recording-time")
            }
            HStack(spacing: 8) {
                Text(L("倍速")).font(.caption).foregroundStyle(.secondary)
                Picker(L("倍速"), selection: Binding(
                    get: { model.rate }, set: { model.setRate($0) })) {
                    ForEach(RecordingPlayerModel.Rate.allCases) { rate in
                        Text(rate.title).tag(rate)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
                .accessibilityIdentifier("recording-rate")
                Spacer()
                if model.finished {
                    Text(L("已播放结束")).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("recording-finished")
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(.bar)
    }
}

// MARK: - Window and coordinator

@MainActor
final class RecordingPlayerWindowController: NSWindowController, NSWindowDelegate {
    var onClose: (() -> Void)?
    var titleHost: String? {
        didSet { updateTitle() }
    }

    init(model: RecordingPlayerModel) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = L("录制回放 — Agent2SSH")
        window.minSize = NSSize(width: 640, height: 420)
        window.isReleasedWhenClosed = false
        window.center()
        let host = NSHostingView(rootView: RecordingPlayerView(model: model))
        host.frame = NSRect(x: 0, y: 0, width: 920, height: 600)
        window.contentView = host
        super.init(window: window)
        window.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(appearanceChanged),
                                               name: .appearancePreferencesChanged, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func appearanceChanged() { updateTitle() }

    private func updateTitle() {
        if let titleHost {
            window?.title = L("录制回放 — \(titleHost)")
        } else {
            window?.title = L("录制回放 — Agent2SSH")
        }
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }
}

/// Opens (or reuses) the single recording playback window.
///
/// Reusing the window for another recording calls `load` on the same model,
/// which bumps the model's generation: the old playback ticker and any reply
/// for the old recording are discarded. Closing the window shuts the model
/// down immediately, cancelling the ticker and detaching the view callbacks.
@MainActor
final class RecordingPlayerCoordinator {
    private weak var workspace: Workspace?
    private var controller: RecordingPlayerWindowController?
    private(set) var model: RecordingPlayerModel?

    init() {}

    func attach(_ workspace: Workspace) {
        self.workspace = workspace
    }

    func launch(_ info: RecordingInfo) {
        guard let workspace else { return }
        if let model, let controller {
            controller.titleHost = info.host
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            Task { await model.load(info: info, service: workspace) }
            return
        }
        let model = RecordingPlayerModel()
        self.model = model
        let controller = RecordingPlayerWindowController(model: model)
        self.controller = controller
        controller.titleHost = info.host
        controller.onClose = { [weak self, weak controller] in
            guard let self, let controller, self.controller === controller else { return }
            model.shutdown()
            self.controller = nil
            self.model = nil
        }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        Task { await model.load(info: info, service: workspace) }
    }

    func shutdown() {
        model?.shutdown()
        controller?.close()
        controller = nil
        model = nil
    }
}


private extension NSColor {
    convenience init(terminalRGB: GhosttyColorRgb) {
        self.init(srgbRed: CGFloat(terminalRGB.r) / 255, green: CGFloat(terminalRGB.g) / 255,
                  blue: CGFloat(terminalRGB.b) / 255, alpha: 1)
    }
}
