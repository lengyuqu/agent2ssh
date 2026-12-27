import Foundation
import GhosttyVt

private func checked(_ result: GhosttyResult, _ at: String = #function) {
    precondition(result == GHOSTTY_SUCCESS, "\(at) result \(result.rawValue)")
}

struct TerminalCell {
    let text: String
    let width: GhosttyCellWide
    let foreground: GhosttyColorRgb?
    let background: GhosttyColorRgb?
    let style: GhosttyStyleFlags
    let selected: Bool
}

struct TerminalFrame {
    let grid: [[TerminalCell]]
    let screenRows: [Int]
    let commandRanges: [TerminalCommandRange]
    let cursorX: Int
    let cursorY: Int
    let cursorInViewport: Bool
    let cursorVisible: Bool
    let cursorStyle: GhosttyCursorStyle
    let foreground: GhosttyColorRgb
    let background: GhosttyColorRgb
    let cursorColor: GhosttyColorRgb?
}

final class GhosttyTerminalModel {
    private var terminal: GhosttyTerminal?
    private var state: GhosttyRenderState?
    private var rows: GhosttyRenderStateRowIterator?
    private var cells: GhosttyRenderStateRowCells?
    private var encoder: GhosttyKeyEncoder?
    private var event: GhosttyKeyEvent?
    private var selectionGesture: GhosttySelectionGesture?
    private var mouseEncoder: GhosttyMouseEncoder?
    private var mouseEvent: GhosttyMouseEvent?
    private var size: GhosttySizeReportSize
    private var writes: [Data] = []
    let commands = TerminalCommandJournal()
    private let trackCommands: Bool
    private var foldedCommands: Set<UUID> = []
    private var clipboardOSC = TerminalClipboardOSC()

    init(cols: UInt16, rows height: UInt16, trackCommands: Bool = false) {
        self.trackCommands = trackCommands
        size = GhosttySizeReportSize(rows: height, columns: cols, cell_width: 8, cell_height: 18)
        checked(ghostty_terminal_new(nil, &terminal, cols, height))
        checked(ghostty_render_state_new(nil, &state))
        checked(ghostty_render_state_row_iterator_new(nil, &rows))
        checked(ghostty_render_state_row_cells_new(nil, &cells))
        checked(ghostty_key_encoder_new(nil, &encoder))
        checked(ghostty_key_event_new(nil, &event))
        checked(ghostty_selection_gesture_new(nil, &selectionGesture))
        checked(ghostty_mouse_encoder_new(nil, &mouseEncoder))
        checked(ghostty_mouse_event_new(nil, &mouseEvent))
        var trackLastCell = true
        checked(ghostty_mouse_encoder_set(mouseEncoder, GHOSTTY_MOUSE_ENCODER_OPT_TRACK_LAST_CELL, &trackLastCell))
        setPalette(.dark)
        checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_USERDATA,
                                    Unmanaged.passUnretained(self).toOpaque()))
        let capture: GhosttyTerminalWritePtyFn = { _, user, bytes, length in
            guard let user, let bytes, length > 0 else { return }
            let vt = Unmanaged<GhosttyTerminalModel>.fromOpaque(user).takeUnretainedValue()
            vt.writes.append(Data(bytes: bytes, count: length))
        }
        checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY,
                                    unsafeBitCast(capture, to: UnsafeRawPointer.self)))
        let prompt: GhosttyTerminalSemanticPromptFn = { _, user, event in
            guard let user, let event else { return }
            let model = Unmanaged<GhosttyTerminalModel>.fromOpaque(user).takeUnretainedValue()
            if model.trackCommands { model.commands.capture(event.pointee) }
        }
        checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT,
                                    unsafeBitCast(prompt, to: UnsafeRawPointer.self)))
        let reset: GhosttyTerminalResetFn = { _, user in
            guard let user else { return }
            let model = Unmanaged<GhosttyTerminalModel>.fromOpaque(user).takeUnretainedValue()
            if model.trackCommands { model.commands.captureReset() }
        }
        checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_RESET,
                                    unsafeBitCast(reset, to: UnsafeRawPointer.self)))

        let reportSize: GhosttyTerminalSizeFn = { _, user, output in
            guard let user, let output else { return false }
            output.pointee = Unmanaged<GhosttyTerminalModel>.fromOpaque(user).takeUnretainedValue().size
            return true
        }
        checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SIZE,
                                    unsafeBitCast(reportSize, to: UnsafeRawPointer.self)))
    }

    deinit {
        commands.releaseAnchors()
        checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY, nil))
        checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SIZE, nil))
        checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_USERDATA, nil))
        ghostty_mouse_event_free(mouseEvent)
        ghostty_mouse_encoder_free(mouseEncoder)
        ghostty_key_event_free(event)
        ghostty_key_encoder_free(encoder)
        ghostty_render_state_row_cells_free(cells)
        ghostty_render_state_row_iterator_free(rows)
        ghostty_render_state_free(state)
        ghostty_selection_gesture_free(selectionGesture, terminal)
        ghostty_terminal_free(terminal)
    }

    func discardClipboardOSC() { clipboardOSC.discard() }

    func feed(_ bytes: Data, offerClipboard: ((String) -> Void)? = nil) {
        if offerClipboard == nil { clipboardOSC.discard() }
        let oscEnd = UInt32(GHOSTTY_TERMINAL_BOUNDARY_OSC_END.rawValue)
        let oscStart = UInt32(GHOSTTY_TERMINAL_BOUNDARY_OSC_START.rawValue)
        let boundaries = offerClipboard == nil ? oscEnd : oscEnd | oscStart
        bytes.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) in
            guard let start = ptr.bindMemory(to: UInt8.self).baseAddress else { return }
            guard trackCommands else {
                ghostty_terminal_vt_write(terminal, start, ptr.count)
                return
            }
            var offset = 0
            while offset < ptr.count {
                if let offerClipboard, let text = clipboardOSC.completeTerminator(nextByte: start[offset]) {
                    offerClipboard(text)
                }
                var stop = GhosttyTerminalWriteStop()
                ghostty_sized_init(&stop, MemoryLayout<GhosttyTerminalWriteStop>.size)
                let result = ghostty_terminal_vt_write_until(terminal, start.advanced(by: offset),
                    ptr.count - offset, boundaries, &stop)
                if (result != GHOSTTY_SUCCESS && result != GHOSTTY_NO_VALUE) || stop.consumed == 0 {
                    clipboardOSC.discard()
                    ghostty_terminal_vt_write(terminal, start.advanced(by: offset), ptr.count - offset)
                    commands.afterWrite(terminal)
                    break
                }
                if let offerClipboard {
                    let end = stop.reached & oscEnd != 0
                    let began = stop.reached & oscStart != 0
                    let count = stop.consumed - (end || began ? 1 : 0)
                    clipboardOSC.consume(UnsafeBufferPointer(start: start.advanced(by: offset), count: count))
                    if end, let text = clipboardOSC.end(bell: stop.end == GHOSTTY_TERMINAL_STRING_END_BEL,
                                                       escape: stop.end == GHOSTTY_TERMINAL_STRING_END_ST_ESC) {
                        offerClipboard(text)
                    }
                    if began { clipboardOSC.start() }
                }
                offset += stop.consumed
                // Capture screen anchors outside the callback, before the next
                // byte of output can change the cursor.
                commands.afterWrite(terminal)
            }
        }
        if trackCommands {
            commands.afterFeed(terminal)
            if !foldedCommands.isEmpty {
                foldedCommands.subtract(commands.invalidatedFolds(foldedCommands, terminal: terminal))
                discardLostFolds()
            }
        }
    }

    func acceptedCommandInput(_ bytes: Data) { commands.acceptedInput(bytes, terminal: terminal) }
    func commandConnectionClosed() { commands.closeConnection(terminal) }
    var canSearchCommandHistory: Bool { commands.acceptsHistory(terminal) }
    func commandBlockText(_ id: UUID, limit: Int = 1_048_576) -> String? {
        commands.text(id: id, terminal: terminal, limit: limit)
    }
    var commandFoldStates: [UUID: TerminalCommandFoldState] { scrollbackLayout().foldStates }

    func locateCommandBlock(_ id: UUID) -> Bool {
        let layout = scrollbackLayout()
        guard let row = commands.startRow(id: id, terminal: terminal) else { return false }
        scroll(to: layout.visibleRow(for: row), in: layout)
        return true
    }

    func toggleCommandFold(_ id: UUID) -> Bool {
        let before = scrollbackLayout()
        guard let state = before.foldStates[id],
              let span = before.spans.first(where: { $0.id == id }) else { return false }
        let anchor = before.rawRow(for: before.top)
        switch state {
        case .expanded:
            guard commands.canFold(id: id, terminal: terminal) else { return false }
            foldedCommands.insert(id)
            if before.isAtBottom { return true }
        case .folded:
            foldedCommands.remove(id)
        }
        // Show the restored rows, even when a folded block was expanded
        // from the live edge. The next input still jumps to the live prompt.
        let after = scrollbackLayout()
        let top = state == .expanded ? anchor : min(anchor, span.rows.lowerBound)
        scroll(to: after.visibleRow(for: top), in: after)
        return true
    }

    private func discardLostFolds() {
        if !foldedCommands.isEmpty { foldedCommands.formIntersection(commands.summaries.map(\.id)) }
    }

    private var scrollbar: GhosttyTerminalScrollbar {
        value(GHOSTTY_TERMINAL_DATA_SCROLLBAR, GhosttyTerminalScrollbar())
    }

    private func scrollbackLayout() -> TerminalScrollbackLayout {
        let bar = scrollbar
        let total = Int(bar.total)
        let height = Int(bar.len)
        let cursor = mouseTracking ? 0 :
            max(0, total - height) + Int(value(GHOSTTY_TERMINAL_DATA_CURSOR_Y, UInt16(0)))
        let spans = trackCommands ? commands.screenSpans(terminal: terminal) : []
        return TerminalScrollbackLayout(total: total, height: height, rawTop: Int(bar.offset),
                                        spans: spans, folded: foldedCommands, foldBefore: cursor)
    }

    func feed(_ string: String) { feed(Data(string.utf8)) }

    func takeWrites() -> [Data] {
        let captured = writes
        writes.removeAll(keepingCapacity: true)
        return captured
    }

    func resize(cols: UInt16, rows: UInt16, cellWidth: UInt32, cellHeight: UInt32) {
        let gridChanged = size.columns != cols || size.rows != rows
        if trackCommands && gridChanged {
            foldedCommands.subtract(commands.invalidatedFolds(terminal: terminal))
        }
        size = GhosttySizeReportSize(rows: rows, columns: cols, cell_width: cellWidth, cell_height: cellHeight)
        checked(ghostty_terminal_resize(terminal, cols, rows, cellWidth, cellHeight))
        if trackCommands && gridChanged {
            commands.anchorsChanged()
            commands.refreshFoldWatches(terminal: terminal)
            discardLostFolds()
        }
    }

    func setPalette(_ palette: TerminalPalette) {
        func rgb(_ color: TerminalPalette.RGB) -> GhosttyColorRgb {
            GhosttyColorRgb(r: color.r, g: color.g, b: color.b)
        }
        var bg = rgb(palette.background)
        var fg = rgb(palette.foreground)
        var cursor = rgb(palette.cursor)
        checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &bg))
        checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &fg))
        checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &cursor))
        // Start from Ghostty's defaults on every switch. Preserve the 6×6×6
        // cube and grayscale ramp, including when returning to a legacy theme.
        checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, nil))
        guard !palette.ansi.isEmpty else { return }
        var colors = [GhosttyColorRgb](repeating: .init(), count: 256)
        colors.withUnsafeMutableBufferPointer { buffer in
            checked(ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT, buffer.baseAddress))
            for (index, hex) in palette.ansi.enumerated() {
                buffer[index] = rgb(TerminalPalette.rgb(hex))
            }
            checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, buffer.baseAddress))
        }
    }

    func hyperlink(at point: GhosttyPointCoordinate) -> String? {
        var ref = GhosttyGridRef()
        guard ghostty_terminal_grid_ref(terminal, .init(tag: GHOSTTY_POINT_TAG_SCREEN,
            value: .init(coordinate: point)), &ref) == GHOSTTY_SUCCESS else { return nil }
        var length = 0
        guard ghostty_grid_ref_hyperlink_uri(&ref, nil, 0, &length) == GHOSTTY_OUT_OF_SPACE else { return nil }
        var bytes = [UInt8](repeating: 0, count: length)
        guard ghostty_grid_ref_hyperlink_uri(&ref, &bytes, bytes.count, &length) == GHOSTTY_SUCCESS else { return nil }
        return String(bytes: bytes.prefix(length), encoding: .utf8)
    }

    func scroll(_ tag: GhosttyTerminalScrollViewportTag) {
        checked(ghostty_terminal_scroll_viewport(terminal, .init(tag: tag, value: .init())))
    }

    func scroll(lines: Int) {
        if !foldedCommands.isEmpty {
            let layout = scrollbackLayout()
            if !layout.hidden.isEmpty {
                scroll(to: layout.top + lines, in: layout)
                return
            }
        }
        checked(ghostty_terminal_scroll_viewport(terminal, .init(
            tag: GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, value: .init(delta: lines))))
    }

    private func scroll(to row: Int, in layout: TerminalScrollbackLayout) {
        if row >= layout.bottom { scroll(GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM) }
        else { scrollRaw(to: layout.rawRow(for: max(0, row))) }
    }

    private func scrollRaw(to row: Int) {
        checked(ghostty_terminal_scroll_viewport(terminal, .init(
            tag: GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW, value: .init(row: row))))
    }

    var mouseTracking: Bool { value(GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, false) }

    var forwardsMouse: Bool {
        guard mouseTracking else { return false }
        let bar = scrollbar
        // Clicks and wheel events over history have no live PTY coordinate.
        return bar.offset + bar.len == bar.total
    }

    func mouse(action: GhosttyMouseAction, button: GhosttyMouseButton, position: GhosttyMousePosition,
               geometry: GhosttyMouseEncoderSize, modifiers: GhosttyMods, buttonPressed: Bool) -> Data {
        checked(ghostty_mouse_encoder_set_from_terminal(mouseEncoder, terminal))
        var size = geometry
        var pressed = buttonPressed
        checked(ghostty_mouse_encoder_set(mouseEncoder, GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &size))
        checked(ghostty_mouse_encoder_set(mouseEncoder, GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &pressed))
        checked(ghostty_mouse_event_set_action(mouseEvent, action))
        checked(ghostty_mouse_event_set_button(mouseEvent, button))
        checked(ghostty_mouse_event_set_mods(mouseEvent, modifiers))
        checked(ghostty_mouse_event_set_position(mouseEvent, position))
        var output = [UInt8](repeating: 0, count: 64)
        var written = 0
        guard ghostty_mouse_encoder_encode(mouseEncoder, mouseEvent, &output, output.count, &written)
            == GHOSTTY_SUCCESS else { return Data() }
        return Data(output.prefix(written))
    }

    func focusReport(focused: Bool) -> Data {
        var mode = GhosttyTerminalModeConfig(mode: ghostty_mode_new(1004, false), value: false)
        guard ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MODE, &mode) == GHOSTTY_SUCCESS,
              mode.value else { return Data() }
        var output = [UInt8](repeating: 0, count: 3)
        var written = 0
        checked(ghostty_focus_encode(focused ? GHOSTTY_FOCUS_GAINED : GHOSTTY_FOCUS_LOST,
                                     &output, output.count, &written))
        return Data(output.prefix(written))
    }

    func selectionEvent(
        _ type: GhosttySelectionGestureEventType,
        at point: GhosttyPointCoordinate,
        space: GhosttyPointTag = GHOSTTY_POINT_TAG_VIEWPORT,
        x: Double,
        y: Double,
        geometry: GhosttySelectionGestureGeometry,
        timestamp: UInt64,
        repeatInterval: UInt64
    ) {
        var ref = GhosttyGridRef()
        let mapped = ghostty_terminal_grid_ref(terminal, .init(tag: space,
            value: .init(coordinate: point)), &ref) == GHOSTTY_SUCCESS
        var event: GhosttySelectionGestureEvent?
        guard ghostty_selection_gesture_event_new(nil, &event, type) == GHOSTTY_SUCCESS else { return }
        defer { ghostty_selection_gesture_event_free(event) }
        if mapped {
            checked(ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REF, &ref))
        }
        if type == GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_PRESS || type == GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_DRAG {
            var position = GhosttySurfacePosition(x: x, y: y)
            checked(ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_POSITION, &position))
        }
        if type == GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_PRESS {
            var timestamp = timestamp
            var repeatInterval = repeatInterval
            clearSelection()
            checked(ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_TIME_NS, &timestamp))
            checked(ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REPEAT_INTERVAL_NS, &repeatInterval))
        } else if type == GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_DRAG {
            var geometry = geometry
            checked(ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_GEOMETRY, &geometry))
        }
        var selection = GhosttySelection()
        if ghostty_selection_gesture_event(selectionGesture, terminal, event, &selection) == GHOSTTY_SUCCESS {
            checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &selection))
        }
    }

    func clearSelection() {
        checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SELECTION, nil))
    }

    func selectAll() {
        var selected = GhosttySelection()
        if ghostty_terminal_select_all(terminal, &selected) == GHOSTTY_SUCCESS {
            checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &selected))
        }
    }

    func copySelection() -> String? {
        var selected = GhosttySelection()
        guard ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_SELECTION, &selected)
            == GHOSTTY_SUCCESS else { return nil }
        guard !foldedCommands.isEmpty else { return nonemptySelection(&selected) }
        let hidden = scrollbackLayout().hidden
        guard !hidden.isEmpty else { return nonemptySelection(&selected) }

        var ordered = GhosttySelection()
        var start = GhosttyPointCoordinate()
        var end = GhosttyPointCoordinate()
        guard ghostty_terminal_selection_ordered(terminal, &selected, GHOSTTY_SELECTION_ORDER_FORWARD, &ordered)
                == GHOSTTY_SUCCESS,
              ghostty_terminal_point_from_grid_ref(terminal, &ordered.start, GHOSTTY_POINT_TAG_SCREEN, &start)
                == GHOSTTY_SUCCESS,
              ghostty_terminal_point_from_grid_ref(terminal, &ordered.end, GHOSTTY_POINT_TAG_SCREEN, &end)
                == GHOSTTY_SUCCESS else { return nil }

        let top = Int(start.y)
        let bottom = Int(end.y)
        let excluded = hidden.filter { $0.lowerBound <= bottom && top <= $0.upperBound }
        guard !excluded.isEmpty else { return nonemptySelection(&selected) }

        let lastColumn = value(GHOSTTY_TERMINAL_DATA_COLS, UInt16(1)) - 1
        var pieces: [String] = []
        var next = top
        for gap in excluded {
            if next < gap.lowerBound {
                let last = gap.lowerBound - 1
                guard let piece = formatSelectionRows(next...last, start: start, end: end,
                                                      lastColumn: lastColumn, rectangle: ordered.rectangle)
                else { return nil }
                pieces.append(piece)
            }
            next = gap.upperBound + 1
        }
        if next <= bottom {
            guard let piece = formatSelectionRows(next...bottom, start: start, end: end,
                                                  lastColumn: lastColumn, rectangle: ordered.rectangle)
            else { return nil }
            pieces.append(piece)
        }
        let text = pieces.joined(separator: "\n")
        return text.isEmpty ? nil : text
    }

    private func nonemptySelection(_ selected: inout GhosttySelection) -> String? {
        guard let text = formatSelection(&selected), !text.isEmpty else { return nil }
        return text
    }

    private func formatSelectionRows(_ rows: ClosedRange<Int>, start: GhosttyPointCoordinate,
                                     end: GhosttyPointCoordinate, lastColumn: UInt16, rectangle: Bool) -> String? {
        let firstColumn = rectangle ? min(start.x, end.x) : rows.lowerBound == Int(start.y) ? start.x : 0
        let finalColumn = rectangle ? max(start.x, end.x) : rows.upperBound == Int(end.y) ? end.x : lastColumn
        let first = GhosttyPoint(tag: GHOSTTY_POINT_TAG_SCREEN,
            value: .init(coordinate: .init(x: firstColumn, y: UInt32(rows.lowerBound))))
        let last = GhosttyPoint(tag: GHOSTTY_POINT_TAG_SCREEN,
            value: .init(coordinate: .init(x: finalColumn, y: UInt32(rows.upperBound))))
        var fragment = GhosttySelection()
        fragment.rectangle = rectangle
        guard ghostty_terminal_grid_ref(terminal, first, &fragment.start) == GHOSTTY_SUCCESS,
              ghostty_terminal_grid_ref(terminal, last, &fragment.end) == GHOSTTY_SUCCESS else { return nil }
        return formatSelection(&fragment)
    }

    private func formatSelection(_ selected: inout GhosttySelection) -> String? {
        var formatter: GhosttyFormatter?
        guard ghostty_formatter_terminal_new(nil, &formatter, terminal) == GHOSTTY_SUCCESS else { return nil }
        defer { ghostty_formatter_free(formatter) }
        var unwrap = true
        checked(ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrap))
        checked(ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_SELECTION, &selected))
        var written = 0
        let probe = ghostty_formatter_format_buf(formatter, nil, 0, &written)
        if probe == GHOSTTY_SUCCESS && written == 0 { return "" }
        guard probe == GHOSTTY_OUT_OF_SPACE else { return nil }
        var bytes = [UInt8](repeating: 0, count: written)
        guard ghostty_formatter_format_buf(formatter, &bytes, bytes.count, &written) == GHOSTTY_SUCCESS else {
            return nil
        }
        return String(decoding: bytes.prefix(written), as: UTF8.self)
    }

    func key(_ key: GhosttyKey, text: String = "", unshifted: String = "",
             mods: GhosttyMods = 0, consumed: GhosttyMods = 0,
             action: GhosttyKeyAction = GHOSTTY_KEY_ACTION_PRESS) -> Data {
        checked(ghostty_key_encoder_set_from_terminal(encoder, terminal))
        checked(ghostty_key_event_set_action(event, action))
        checked(ghostty_key_event_set_key(event, key))
        checked(ghostty_key_event_set_mods(event, mods))
        checked(ghostty_key_event_set_consumed_mods(event, consumed))
        checked(ghostty_key_event_set_unshifted_codepoint(event, unshifted.unicodeScalars.first?.value ?? 0))
        var output = [UInt8](repeating: 0, count: max(128, text.utf8.count * 2))
        var written = 0
        return Data(text.utf8).withUnsafeBytes { raw in
            checked(ghostty_key_event_set_utf8(event, .init(
                ptr: raw.bindMemory(to: UInt8.self).baseAddress, len: raw.count)))
            defer { checked(ghostty_key_event_set_utf8(event, .init())) }
            let result = ghostty_key_encoder_encode(encoder, event, &output, output.count, &written)
            if result == GHOSTTY_OUT_OF_SPACE {
                output = [UInt8](repeating: 0, count: written)
                guard ghostty_key_encoder_encode(encoder, event, &output, output.count, &written)
                        == GHOSTTY_SUCCESS else { return Data() }
            } else if result != GHOSTTY_SUCCESS {
                return Data()
            }
            return Data(output.prefix(written))
        }
    }

    func paste(_ bytes: Data, source: GhosttyPasteSource = GHOSTTY_PASTE_SOURCE_CLIPBOARD)
        -> (GhosttyResult, Bool) {
        let mimeName = Array("text/plain".utf8)
        var pasted = false
        let result = mimeName.withUnsafeBufferPointer { mimeBytes in
            var mime = GhosttyString(ptr: mimeBytes.baseAddress, len: mimeBytes.count)
            return withUnsafePointer(to: &mime) { mimePtr in
                bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                    var text = GhosttyString(ptr: raw.bindMemory(to: UInt8.self).baseAddress,
                                             len: raw.count)
                    return withUnsafeMutablePointer(to: &text) { textPtr in
                        var request = GhosttyPaste()
                        ghostty_sized_init(&request, MemoryLayout<GhosttyPaste>.size)
                        request.source = source
                        request.mimes = mimePtr
                        request.mimes_len = 1
                        request.reader = GhosttyMimeReader(read: { context, _, writer in
                            guard let context, let write = writer.write else { return false }
                            let text = context.assumingMemoryBound(to: GhosttyString.self).pointee
                            return write(writer.userdata, text.ptr, text.len)
                        }, userdata: UnsafeMutableRawPointer(textPtr))
                        return ghostty_terminal_paste(terminal, &request, &pasted)
                    }
                }
            }
        }
        return (result, pasted)
    }

    func value<T>(_ type: GhosttyTerminalData, _ initial: T) -> T {
        var value = initial
        checked(withUnsafeMutablePointer(to: &value) { ptr in
            ghostty_terminal_get(terminal, type, ptr)
        })
        return value
    }

    func frame() -> TerminalFrame {
        let layout = scrollbackLayout()
        let requested = layout.screenRows
        let grid = readScreenRows(requested, layout: layout)
        let screenRows = Array(requested.prefix(grid.count))
        var cursor = GhosttyRenderStateCursor()
        ghostty_sized_init(&cursor, MemoryLayout<GhosttyRenderStateCursor>.size)
        checked(ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_CURSOR, &cursor))
        let rawCursorRow = max(0, layout.total - layout.height) +
            Int(value(GHOSTTY_TERMINAL_DATA_CURSOR_Y, UInt16(0)))
        let cursorRow = screenRows.firstIndex(of: rawCursorRow)
        var colors = GhosttyRenderStateColors()
        ghostty_sized_init(&colors, MemoryLayout<GhosttyRenderStateColors>.size)
        checked(ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors))
        return TerminalFrame(grid: grid, screenRows: screenRows,
                             commandRanges: layout.commandRanges(in: screenRows),
                             cursorX: cursor.viewport_has_value ? Int(cursor.viewport_x) :
                                Int(value(GHOSTTY_TERMINAL_DATA_CURSOR_X, UInt16(0))),
                             cursorY: cursorRow ?? 0,
                             cursorInViewport: cursorRow != nil, cursorVisible: cursor.visible,
                             cursorStyle: cursor.visual_style, foreground: colors.foreground,
                             background: colors.background, cursorColor: colors.cursor_has_value ? colors.cursor : nil)
    }

    /// The C renderer reads a viewport-sized window. Read only the requested
    /// rows across any folds and restore the actual viewport before returning
    /// to input processing. At the live edge, keep Ghostty's follow mode.
    private func readScreenRows(_ requested: [Int], layout: TerminalScrollbackLayout) -> [[TerminalCell]] {
        var top = layout.rawTop
        var moved = false
        var next = 0
        var grid: [[TerminalCell]] = []
        let bottom = max(0, layout.total - layout.height)
        defer {
            if moved {
                if layout.isAtBottom { scroll(GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM) }
                else { scrollRaw(to: layout.rawTop) }
                checked(ghostty_render_state_update(state, terminal))
            }
        }

        repeat {
            if next < requested.count, requested[next] < top || requested[next] >= top + layout.height {
                top = min(requested[next], bottom)
                scrollRaw(to: top)
                moved = true
            }
            checked(ghostty_render_state_update(state, terminal))
            checked(ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &rows))
            var screenRow = top
            while next < requested.count, ghostty_render_state_row_iterator_next(rows) {
                defer { screenRow += 1 }
                guard screenRow == requested[next] else { continue }
                checked(ghostty_render_state_row_get(rows, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &cells))
                var row: [TerminalCell] = []
                while ghostty_render_state_row_cells_next(cells) { row.append(readCell()) }
                grid.append(row)
                next += 1
            }
            // A renderer returning fewer rows than its scrollbar advertises
            // must not loop indefinitely.
            if next < requested.count, requested[next] < top + layout.height { break }
        } while next < requested.count

        return grid
    }

    private func readCell() -> TerminalCell {
        var n: UInt32 = 0
        checked(ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN, &n))
        var points = [UInt32](repeating: 0, count: Int(n))
        if n > 0 {
            points.withUnsafeMutableBufferPointer { ptr in
                var buffer = GhosttyCodepointBuffer(ptr: ptr.baseAddress, cap: ptr.count, len: 0)
                checked(ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF, &buffer))
                precondition(buffer.len == ptr.count)
            }
        }
        var raw: GhosttyCell = 0
        var width = GHOSTTY_CELL_WIDE_NARROW
        var style = GhosttyStyle()
        var selected = false
        checked(ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw))
        checked(ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &width))
        checked(ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style))
        checked(ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_SELECTED, &selected))
        func rgb(_ field: GhosttyRenderStateRowCellsData) -> GhosttyColorRgb? {
            var color = GhosttyColorRgb()
            let result = ghostty_render_state_row_cells_get(cells, field, &color)
            if result == GHOSTTY_NO_VALUE { return nil }
            checked(result)
            return color
        }
        return TerminalCell(text: String(String.UnicodeScalarView(points.compactMap(UnicodeScalar.init))),
                    width: width,
                    foreground: rgb(GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR),
                    background: rgb(GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR),
                    style: style.flags, selected: selected)
    }
}
