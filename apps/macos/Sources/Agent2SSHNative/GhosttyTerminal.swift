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
        var background = GhosttyColorRgb(r: 14, g: 17, b: 21)
        var foreground = GhosttyColorRgb(r: 224, g: 230, b: 240)
        checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &background))
        checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &foreground))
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

    func feed(_ bytes: Data) {
        bytes.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) in
            guard let start = ptr.bindMemory(to: UInt8.self).baseAddress else { return }
            guard trackCommands else {
                ghostty_terminal_vt_write(terminal, start, ptr.count)
                return
            }
            var offset = 0
            while offset < ptr.count {
                var stop = GhosttyTerminalWriteStop()
                ghostty_sized_init(&stop, MemoryLayout<GhosttyTerminalWriteStop>.size)
                let result = ghostty_terminal_vt_write_until(terminal, start.advanced(by: offset),
                    ptr.count - offset, UInt32(GHOSTTY_TERMINAL_BOUNDARY_OSC_END.rawValue), &stop)
                if (result != GHOSTTY_SUCCESS && result != GHOSTTY_NO_VALUE) || stop.consumed == 0 {
                    ghostty_terminal_vt_write(terminal, start.advanced(by: offset), ptr.count - offset)
                    commands.afterWrite(terminal)
                    break
                }
                offset += stop.consumed
                // Capture screen anchors outside the callback, before the next
                // byte of output can change the cursor.
                commands.afterWrite(terminal)
            }
        }
        if trackCommands { commands.afterFeed(terminal) }
    }

    func acceptedCommandInput(_ bytes: Data) { commands.acceptedInput(bytes, terminal: terminal) }
    func commandConnectionClosed() { commands.closeConnection(terminal) }
    var canSearchCommandHistory: Bool { commands.acceptsHistory(terminal) }
    func commandBlockText(_ id: UUID, limit: Int = 1_048_576) -> String? {
        commands.text(id: id, terminal: terminal, limit: limit)
    }
    func locateCommandBlock(_ id: UUID) -> Bool { commands.locate(id: id, terminal: terminal) }
    func visibleCommandRanges() -> [TerminalCommandRange] { commands.visibleRanges(terminal: terminal) }

    func feed(_ string: String) { feed(Data(string.utf8)) }

    func takeWrites() -> [Data] {
        let captured = writes
        writes.removeAll(keepingCapacity: true)
        return captured
    }

    func resize(cols: UInt16, rows: UInt16, cellWidth: UInt32, cellHeight: UInt32) {
        size = GhosttySizeReportSize(rows: rows, columns: cols, cell_width: cellWidth, cell_height: cellHeight)
        checked(ghostty_terminal_resize(terminal, cols, rows, cellWidth, cellHeight))
        if trackCommands { commands.anchorsChanged() }
    }

    func setColors(background: GhosttyColorRgb, foreground: GhosttyColorRgb) {
        var bg = background
        var fg = foreground
        checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &bg))
        checked(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &fg))
    }

    func scroll(_ tag: GhosttyTerminalScrollViewportTag) {
        checked(ghostty_terminal_scroll_viewport(terminal, .init(tag: tag, value: .init())))
    }

    func scroll(lines: Int) {
        checked(ghostty_terminal_scroll_viewport(terminal, .init(
            tag: GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, value: .init(delta: lines))))
    }

    var mouseTracking: Bool { value(GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, false) }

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
        x: Double,
        y: Double,
        geometry: GhosttySelectionGestureGeometry,
        timestamp: UInt64,
        repeatInterval: UInt64
    ) {
        var ref = GhosttyGridRef()
        let mapped = ghostty_terminal_grid_ref(terminal, .init(tag: GHOSTTY_POINT_TAG_VIEWPORT,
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
        var formatter: GhosttyFormatter?
        guard ghostty_formatter_terminal_new(nil, &formatter, terminal) == GHOSTTY_SUCCESS else { return nil }
        defer { ghostty_formatter_free(formatter) }
        var unwrap = true
        checked(ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrap))
        checked(ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_SELECTION, &selected))
        var written = 0
        guard ghostty_formatter_format_buf(formatter, nil, 0, &written) == GHOSTTY_OUT_OF_SPACE else {
            return nil
        }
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
        checked(ghostty_render_state_update(state, terminal))
        var cursor = GhosttyRenderStateCursor()
        ghostty_sized_init(&cursor, MemoryLayout<GhosttyRenderStateCursor>.size)
        checked(ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_CURSOR, &cursor))
        checked(ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &rows))
        var grid: [[TerminalCell]] = []
        while ghostty_render_state_row_iterator_next(rows) {
            checked(ghostty_render_state_row_get(rows, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &cells))
            var row: [TerminalCell] = []
            while ghostty_render_state_row_cells_next(cells) { row.append(readCell()) }
            grid.append(row)
        }
        var colors = GhosttyRenderStateColors()
        ghostty_sized_init(&colors, MemoryLayout<GhosttyRenderStateColors>.size)
        checked(ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors))
        return TerminalFrame(grid: grid,
                             cursorX: cursor.viewport_has_value ? Int(cursor.viewport_x) : 0,
                             cursorY: cursor.viewport_has_value ? Int(cursor.viewport_y) : 0,
                             cursorInViewport: cursor.viewport_has_value, cursorVisible: cursor.visible,
                             cursorStyle: cursor.visual_style, foreground: colors.foreground,
                             background: colors.background, cursorColor: colors.cursor_has_value ? colors.cursor : nil)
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
