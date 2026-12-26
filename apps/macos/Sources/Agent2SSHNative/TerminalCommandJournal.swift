import Foundation
import GhosttyVt

enum TerminalCommandPanelMode: Equatable {
    case blocks, history
}

enum TerminalCommandOrigin: String, Equatable, Sendable {
    case shell, inferred
}

enum TerminalCommandState: String, Equatable, Sendable {
    case submitted, running, finished, promptReturned, connectionEnded

    var title: String {
        switch self {
        case .submitted: L("已提交输入")
        case .running: L("运行中")
        case .finished: L("已结束")
        case .promptReturned: L("提示符已返回")
        case .connectionEnded: L("结果待确认")
        }
    }
}

struct TerminalCommandBlockInfo: Identifiable, Equatable, Sendable {
    let id: UUID
    var command: String?
    let startedAt: Date
    var endedAt: Date?
    var exitCode: Int?
    var origin: TerminalCommandOrigin
    var state: TerminalCommandState
}

struct TerminalHistoryEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    let text: String
    let submittedAt: Date
    let origin: TerminalCommandOrigin
}

/// Ghostty owns the page list. Tracked references survive scrolling and reflow,
/// and become invalid when the referenced cells are discarded.
private final class CommandGridAnchor {
    let ref: GhosttyTrackedGridRef

    init?(terminal: GhosttyTerminal?, point: GhosttyPoint) {
        var value: GhosttyTrackedGridRef?
        guard ghostty_terminal_grid_ref_track(terminal, point, &value) == GHOSTTY_SUCCESS,
              let value else { return nil }
        ref = value
    }

    deinit { ghostty_tracked_grid_ref_free(ref) }

    func point(_ tag: GhosttyPointTag = GHOSTTY_POINT_TAG_SCREEN) -> GhosttyPointCoordinate? {
        var point = GhosttyPointCoordinate()
        guard ghostty_tracked_grid_ref_point(ref, tag, &point) == GHOSTTY_SUCCESS else { return nil }
        return point
    }
}

/// Shell integration is the authoritative boundary. For an ordinary POSIX
/// prompt only a constrained logical cursor line is inspected; inferred
/// blocks never claim an exit code or that the remote command completed.
enum TerminalPromptRecognizer {
    private static let patterns = [
        #"^PS(?:\s+[^>\r\n]{0,200})?>"#,
        #"^(?:[A-Za-z]:\\|\\\\)[^>\r\n]{0,200}>"#,
        #"^(?:(?:\([^)\r\n]{1,80}\)|\[[^\]\r\n]{1,120}\])\s*)*[^\s@:\r\n]+@[^\s:\r\n]+(?:(?::|\s+)[^#$%>\r\n]{0,160})?[#$%>]"#,
        #"^\[[^\]\r\n]{1,160}\][#$%>]"#,
        #"^[A-Za-z0-9._-]{1,80}:[^#$%>\r\n]{0,120}\s+[A-Za-z0-9._-]{1,80}[#$%>]"#,
        #"^(?:[^❯➜➤λ\r\n]{1,160}\s)?[❯➜➤λ](?=\s|$)"#,
        #"^[A-Za-z][A-Za-z0-9._-]{0,60}[#$%>](?=\s|$)"#,
        #"^[#$%>](?=\s|$)"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    /// Generic prompts such as "poc>" and "Answer>" have the same shape but
    /// can belong to different programs. Require the original literal in that
    /// case. Structured shell prompts can legitimately change directories.
    static func matchesReturn(_ text: String, previous: String?) -> Bool {
        guard let current = patternIndex(text) else { return false }
        guard let previous else { return true }
        let old = previous.trimmingCharacters(in: .whitespaces)
        let new = text.trimmingCharacters(in: .whitespaces)
        if old == new { return true }
        guard let prior = patternIndex(previous) else { return false }
        if prior == current && current < patterns.count - 2 { return true }
        // Short directory-name prompts such as "repo$" can change after cd.
        return old.last.map { ["#", "$", "%"].contains(String($0)) } == true
            && new.last.map { ["#", "$", "%"].contains(String($0)) } == true
    }

    private static func patternIndex(_ text: String) -> Int? {
        let value = text as NSString
        let range = NSRange(location: 0, length: value.length)
        return patterns.firstIndex { regex in
            guard let match = regex.firstMatch(in: text, range: range) else { return false }
            return value.substring(from: NSMaxRange(match.range)).trimmingCharacters(in: .whitespaces).isEmpty
        }
    }
}

/// Best-effort shell input for terminals that don't report command text.
/// Only input accepted while at a recognised prompt is observed. A complex
/// edit invalidates this estimate; the echoed grid, when available, supplies
/// the eventual command instead.
struct TerminalInputEstimate {
    private(set) var text = ""
    private(set) var reliable = true
    private(set) var hasInput = false
    private var escape = [UInt8]()
    private var bracketedPaste = false
    private var utf8 = [UInt8]()
    private var previousCR = false
    static let byteLimit = 48 * 1024

    mutating func reset() { self = TerminalInputEstimate() }

    enum Event { case submitted(String?), cancelled }

    static func isSubmission(_ data: Data) -> Bool {
        if data == Data([13]) || data == Data([10]) || data == Data([13, 10]) { return true }
        return data.count <= 32 && data.first == 27 && isEncodedReturn(String(decoding: data, as: UTF8.self))
    }

    /// Ghostty uses the Kitty keyboard protocol when the remote requests
    /// enhanced keys. Unmodified Return and keypad Enter can then be CSI-u
    /// instead of CR. Modified or release events aren't shell submissions.
    private static func isEncodedReturn(_ sequence: String) -> Bool {
        guard sequence.hasPrefix("\u{1b}["), sequence.hasSuffix("u") else { return false }
        let fields = sequence.dropFirst(2).dropLast().split(separator: ";", omittingEmptySubsequences: false)
        guard let code = fields.first?.split(separator: ":").first,
              code == "13" || code == "57414" else { return false }
        guard fields.count > 1 else { return true }
        return ["", "1", "1:1", "1:2", ":1", ":2"].contains(String(fields[1]))
    }

    mutating func consume(_ data: Data) -> [Event] {
        var events: [Event] = []
        if !data.isEmpty { hasInput = true }
        for byte in data {
            if !escape.isEmpty {
                escape.append(byte)
                if escape.count == 2 && byte != 91 && byte != 79 {
                    reliable = false
                    escape.removeAll()
                } else if escape.count >= 3 && ((0x40...0x7e).contains(byte) || escape.count >= 32) {
                    let sequence = String(decoding: escape, as: UTF8.self)
                    if sequence == "\u{1b}[200~" { bracketedPaste = true }
                    else if sequence == "\u{1b}[201~" { bracketedPaste = false }
                    else if !bracketedPaste && Self.isEncodedReturn(sequence) {
                        events.append(.submitted(reliable ? text : nil))
                        text = ""
                        reliable = true
                        previousCR = false
                    } else { reliable = false }
                    escape.removeAll()
                }
                continue
            }
            if byte == 27 {
                flushUTF8()
                escape = [byte]
                continue
            }
            if byte >= 32 && byte != 127 {
                utf8.append(byte)
                previousCR = false
                if utf8.count + text.utf8.count > Self.byteLimit {
                    reliable = false
                    utf8.removeAll()
                }
                continue
            }
            flushUTF8()
            if bracketedPaste {
                if byte == 10 || byte == 13 || byte == 9 {
                    if byte == 10 && previousCR { previousCR = false; continue }
                    if text.utf8.count < Self.byteLimit { text.append(byte == 9 ? "\t" : "\n") }
                    else { reliable = false }
                    previousCR = byte == 13
                } else {
                    // A control byte inside a paste is literal input, not a
                    // local editing shortcut or command submission.
                    reliable = false
                    previousCR = false
                }
                continue
            }
            switch byte {
            case 13, 10:
                if byte == 10 && previousCR { previousCR = false; continue }
                events.append(.submitted(reliable ? text : nil))
                text = ""
                reliable = true
                previousCR = byte == 13
            case 3:
                reset()
                events.append(.cancelled)
            case 8, 127:
                if !text.isEmpty { text.removeLast() }
                previousCR = false
            case 21: // Ctrl-U
                text = ""
                previousCR = false
            default:
                reliable = false
                previousCR = false
            }
        }
        flushUTF8(keepIncomplete: true)
        return events
    }

    private mutating func flushUTF8(keepIncomplete: Bool = false) {
        guard !utf8.isEmpty else { return }
        if let value = String(bytes: utf8, encoding: .utf8) {
            text.append(value)
            utf8.removeAll()
        } else if keepIncomplete {
            // Keep a partial scalar if a paste/IME delivery was split at a
            // UTF-8 boundary, while consuming any complete prefix.
            for tail in 1...min(3, utf8.count) {
                let split = utf8.count - tail
                if let prefix = String(bytes: utf8.prefix(split), encoding: .utf8),
                   (0xc2...0xf4).contains(utf8[split]) {
                    text.append(prefix)
                    utf8.removeFirst(split)
                    return
                }
            }
            reliable = false
            utf8.removeAll()
        } else {
            reliable = false
            utf8.removeAll()
        }
    }
}

private struct SemanticCommandEvent {
    let kind: GhosttySemanticPromptKind
    let prompt: GhosttySemanticPromptPromptKind
    let command: String?
    let exitCode: Int?
}

/// No VT parsing in this object. Ghostty reports integration events, and we
/// sample the exact grid at an OSC boundary after the C write returns.
final class TerminalCommandJournal {
    private struct FoldWatch {
        let start: CommandGridAnchor
        let end: CommandGridAnchor
        let fingerprint: Int
    }

    private final class Block {
        var info: TerminalCommandBlockInfo
        let start: CommandGridAnchor
        var end: CommandGridAnchor?
        var endBeforeBoundary = false
        var endSharesRow = false
        var foldWatch: FoldWatch?
        var foldInvalidated = false
        var mayBeContinuation = false

        init(info: TerminalCommandBlockInfo, start: CommandGridAnchor) {
            self.info = info
            self.start = start
        }
    }

    private static let blockLimit = 200
    private static let historyLimit = 200
    private var blocks: [Block] = []
    private(set) var history: [TerminalHistoryEntry] = []
    private var active: Block?
    private var promptAnchor: CommandGridAnchor?
    private var inputAnchor: CommandGridAnchor?
    private var estimate = TerminalInputEstimate()
    private var semanticSeen = false
    private var inferredPrompt: String?
    private enum InputContext { case none, primary, continuation }
    private var inputContext = InputContext.none
    private var acceptingInput: Bool { inputContext != .none }
    private var awaitingPrompt = false
    private var pendingPromptKind: GhosttySemanticPromptPromptKind?
    private var preserveEstimate = false
    private var redrawingSubmission = false
    private var echoPending = false
    private var rightPromptAnchor: CommandGridAnchor?
    private var markers: [SemanticCommandEvent] = []
    private var resetPending = false

    var summaries: [TerminalCommandBlockInfo] { blocks.map(\.info) }

    func capture(_ event: GhosttyTerminalSemanticPrompt) {
        let command = event.command.len > 0 && event.command.len <= TerminalInputEstimate.byteLimit
            ? event.command.ptr.map { String(decoding: UnsafeBufferPointer(start: $0, count: event.command.len), as: UTF8.self) }
            : nil
        markers.append(SemanticCommandEvent(kind: event.kind, prompt: event.prompt_kind,
            command: command, exitCode: event.has_exit_code ? Int(event.exit_code) : nil))
    }

    func captureReset() { resetPending = true; markers.removeAll() }

    func releaseAnchors() {
        active = nil
        blocks.removeAll()
        promptAnchor = nil
        inputAnchor = nil
        rightPromptAnchor = nil
    }

    func afterWrite(_ terminal: GhosttyTerminal?) {
        if resetPending {
            resetPending = false
            releaseAnchors()
            inputContext = .none
            semanticSeen = false
            inferredPrompt = nil
            awaitingPrompt = false
            pendingPromptKind = nil
            preserveEstimate = false
            redrawingSubmission = false
            echoPending = false
            estimate.reset()
        }
        let events = markers
        markers.removeAll(keepingCapacity: true)
        guard isPrimary(terminal) else { return }
        for event in events { apply(event, terminal: terminal) }
    }

    func afterFeed(_ terminal: GhosttyTerminal?) {
        guard isPrimary(terminal) else { return }
        prune()
        // A single accepted edit can race its remote echo. Only read the
        // visible line for a later submission, after output has been received.
        if acceptingInput { echoPending = false }

        if semanticSeen {
            if active == nil && !acceptingInput && !awaitingPrompt &&
                (pendingPromptKind == nil || pendingPromptKind == GHOSTTY_SEMANTIC_PROMPT_PROMPT_PRIMARY) &&
                value(terminal, GHOSTTY_TERMINAL_DATA_CURSOR_AT_PROMPT, false) {
                armPrompt(terminal, start: promptAnchor, preservingEstimate: preserveEstimate)
                preserveEstimate = false
            }
            return
        }
        if inputContext == .primary {
            // The prompt can arrive in several SSH messages, for instance
            // "poc>" followed by its trailing space. Advance the input anchor
            // until the user actually starts editing.
            if !estimate.hasInput, let line = promptLine(terminal),
               let boundary = inferredBoundary(terminal, line: line),
               let original = promptAnchor?.point(), let current = boundary.point(),
               original.x == current.x && original.y == current.y {
                rememberPrompt(terminal, start: boundary)
                inputAnchor = cursorAnchor(terminal)
            }
            return
        }
        guard let line = promptLine(terminal) else { return }
        guard let boundary = inferredBoundary(terminal, line: line) else {
            // A typical PS2 continuation may appear in a plain shell. Without
            // shell markers there is no way to reconstruct the eventual
            // multi-line command exactly. Keep its block, omit the partial
            // command from local history.
            if let active, active.info.state == .submitted {
                active.mayBeContinuation = line.text.trimmingCharacters(in: .whitespaces) == ">" &&
                    inferredPrompt?.trimmingCharacters(in: .whitespaces) != ">"
            }
            return
        }
        if let active, let start = active.start.point(), let current = boundary.point(),
           current.y > start.y {
            close(terminal, before: boundary, state: .promptReturned)
        }
        if active == nil {
            if awaitingPrompt, let previous = promptAnchor?.point(), let current = boundary.point(),
               current.y <= previous.y { return }
            rememberPrompt(terminal, start: boundary)
            armPrompt(terminal, start: boundary)
        }
    }

    func anchorsChanged() { prune() }

    func acceptsHistory(_ terminal: GhosttyTerminal?) -> Bool {
        isPrimary(terminal) && inputContext == .primary && active == nil
    }

    func acceptedInput(_ data: Data, terminal: GhosttyTerminal?) {
        guard isPrimary(terminal) else { return }
        guard acceptingInput else {
            // Only additional user input at a potential PS2 prompt makes the
            // initial fragment ambiguous. A command that simply prints ">"
            // must still remain in history.
            if !data.isEmpty, let active, active.mayBeContinuation {
                active.info.command = nil
                active.mayBeContinuation = false
            }
            return
        }
        let submissionOnly = TerminalInputEstimate.isSubmission(data)
        let canUseEcho = submissionOnly && !echoPending
        if !submissionOnly { echoPending = true }
        let events = estimate.consume(data)
        for event in events {
            switch event {
            case .cancelled:
                if inputContext == .continuation { active?.info.command = nil }
                inputContext = .none
                awaitingPrompt = true
                inputAnchor = nil
            case let .submitted(candidate):
                guard acceptingInput else { return }
                let context = inputContext
                let command = candidate ?? (canUseEcho ? echoedInput(terminal) : nil)
                inputContext = .none
                awaitingPrompt = true
                if context == .continuation, let active {
                    if let prefix = active.info.command, let command {
                        active.info.command = validCommand(prefix + "\n" + command)
                    } else { active.info.command = nil }
                } else if let normalized = validCommand(command) {
                    open(terminal, command: normalized, origin: .inferred, state: .submitted)
                } else if candidate == nil {
                    // The submission happened but the edited command text
                    // may be unknown. Preserve the block without inventing
                    // a command for history.
                    open(terminal, command: nil, origin: .inferred, state: .submitted)
                }
            }
        }
    }

    func closeConnection(_ terminal: GhosttyTerminal?) {
        close(terminal, before: cursorAnchor(terminal), state: .connectionEnded, atCursor: true)
        inputContext = .none
        estimate.reset()
    }

    func text(id: UUID, terminal: GhosttyTerminal?, limit: Int = 1_048_576) -> String? {
        guard isPrimary(terminal), let block = blocks.first(where: { $0.info.id == id }),
              let first = block.start.point(),
              let last = endPoint(block, terminal: terminal),
              ordered(first, last) else { return nil }
        return format(terminal, from: first, through: last, limit: limit)
    }

    func startRow(id: UUID, terminal: GhosttyTerminal?) -> Int? {
        guard isPrimary(terminal) else { return nil }
        return blocks.first(where: { $0.info.id == id })?.start.point().map { Int($0.y) }
    }

    func screenSpans(terminal: GhosttyTerminal?) -> [TerminalCommandSpan] {
        guard isPrimary(terminal) else { return [] }
        let starts = blocks.map { $0.start.point() }
        let promptRow = active == nil ? promptAnchor?.point().map { Int($0.y) } : nil
        return blocks.enumerated().compactMap { index, block in
            guard let first = starts[index], let last = endPoint(block, terminal: terminal),
                  ordered(first, last) else { return nil }
            let firstRow = Int(first.y)
            let lastRow = Int(last.y)
            var foldEnd: Int?
            if block.info.endedAt != nil, !block.foldInvalidated {
                // Never hide a row shared with a subsequent block or prompt.
                // OSC D can also land partway through an output row.
                let nextRow = starts.dropFirst(index + 1).lazy.compactMap { $0 }.first.map { Int($0.y) }
                let lastOwned = min(lastRow - (block.endSharesRow ? 1 : 0),
                                    (nextRow ?? promptRow ?? lastRow + 1) - 1)
                if firstRow < lastOwned { foldEnd = lastOwned }
            }
            return TerminalCommandSpan(id: block.info.id, rows: firstRow...lastRow, lastFoldableRow: foldEnd)
        }
    }

    /// A program can repaint active rows without allocating new grid cells.
    /// Record only the mutable suffix when the command completes. Check it
    /// before folding and while folded, without scanning older scrollback.
    private func watchFold(_ block: Block, from top: Int, through bottom: Int, terminal: GhosttyTerminal?) {
        block.foldWatch = nil
        let activeTop = value(terminal, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, 0)
        guard bottom > top, bottom >= activeTop else { return }
        let first = GhosttyPointCoordinate(x: 0, y: UInt32(max(activeTop, top)))
        let last = GhosttyPointCoordinate(x: value(terminal, GHOSTTY_TERMINAL_DATA_COLS, UInt16(1)) - 1,
                                         y: UInt32(bottom))
        guard let start = anchor(terminal, point: first), let end = anchor(terminal, point: last),
              let digest = fingerprint(terminal, from: first, through: last) else {
            block.foldInvalidated = true
            return
        }
        block.foldWatch = FoldWatch(start: start, end: end, fingerprint: digest)
    }

    func canFold(id: UUID, terminal: GhosttyTerminal?) -> Bool {
        guard isPrimary(terminal), let block = blocks.first(where: { $0.info.id == id }) else { return false }
        return validateFold(block, activeTop: value(terminal, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, 0),
                            terminal: terminal)
    }

    /// A nil scope is used before a resize, when all watched anchors need to
    /// be checked before reflow changes their row boundaries.
    func invalidatedFolds(_ folded: Set<UUID>? = nil, terminal: GhosttyTerminal?) -> [UUID] {
        guard isPrimary(terminal) else { return [] }
        let activeTop = value(terminal, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, 0)
        return blocks.compactMap { block in
            if let folded, !folded.contains(block.info.id) { return nil }
            return validateFold(block, activeTop: activeTop, terminal: terminal) ? nil : block.info.id
        }
    }

    func refreshFoldWatches(terminal: GhosttyTerminal?) {
        guard isPrimary(terminal) else { return }
        let byID = Dictionary(uniqueKeysWithValues: blocks.map { ($0.info.id, $0) })
        for span in screenSpans(terminal: terminal) {
            guard let block = byID[span.id] else { continue }
            block.foldWatch = nil
            if let last = span.lastFoldableRow {
                watchFold(block, from: span.rows.lowerBound, through: last, terminal: terminal)
            }
        }
    }

    private func validateFold(_ block: Block, activeTop: Int, terminal: GhosttyTerminal?) -> Bool {
        guard !block.foldInvalidated else { return false }
        guard let watch = block.foldWatch else { return true }
        guard let first = watch.start.point(), let last = watch.end.point(), ordered(first, last),
              fingerprint(terminal, from: first, through: last) == watch.fingerprint else {
            block.foldWatch = nil
            block.foldInvalidated = true
            return false
        }
        // Compare once more after a write that moves the defended rows into
        // scrollback. Their last active write may also repaint them.
        if Int(last.y) < activeTop { block.foldWatch = nil }
        return true
    }

    private func endPoint(_ block: Block, terminal: GhosttyTerminal?) -> GhosttyPointCoordinate? {
        if block.info.endedAt != nil {
            return block.endBeforeBoundary
                ? lastOutputPoint(terminal, before: block.end)
                : block.end?.point()
        }
        return lastOutputPoint(terminal, before: cursorAnchor(terminal), atCursor: true)
    }

    private func apply(_ event: SemanticCommandEvent, terminal: GhosttyTerminal?) {
        semanticSeen = true
        switch event.kind {
        case GHOSTTY_SEMANTIC_PROMPT_PROMPT_START:
            pendingPromptKind = event.prompt
            if event.prompt == GHOSTTY_SEMANTIC_PROMPT_PROMPT_RIGHT {
                rightPromptAnchor = cursorAnchor(terminal)
                return
            }
            guard event.prompt == GHOSTTY_SEMANTIC_PROMPT_PROMPT_PRIMARY else { return }

            let start = cursorAnchor(terminal)
            if let active, active.info.state == .submitted,
               let previous = active.start.point(), let current = start?.point(),
               previous.y == current.y {
                // Resize can redraw the same prompt after Return was queued
                // but before the shell has acted on it.
                redrawingSubmission = true
                return
            }
            redrawingSubmission = false
            if active == nil && inputContext == .primary {
                // The integration can redraw PS1 without a command having
                // been submitted. Keep the local input estimate.
                preserveEstimate = true
            } else if active != nil || awaitingPrompt {
                preserveEstimate = false
            }
            if active != nil {
                close(terminal, before: start, state: .promptReturned)
            }
            promptAnchor = start
            rightPromptAnchor = nil
            inputAnchor = nil
            inputContext = .none
            awaitingPrompt = false
            if !preserveEstimate {
                estimate.reset()
                echoPending = false
            }
        case GHOSTTY_SEMANTIC_PROMPT_INPUT_START:
            let kind = pendingPromptKind
            pendingPromptKind = nil
            if kind == GHOSTTY_SEMANTIC_PROMPT_PROMPT_RIGHT { return }
            if redrawingSubmission && kind == GHOSTTY_SEMANTIC_PROMPT_PROMPT_PRIMARY {
                redrawingSubmission = false
                return
            }
            if kind == GHOSTTY_SEMANTIC_PROMPT_PROMPT_CONTINUATION ||
                kind == GHOSTTY_SEMANTIC_PROMPT_PROMPT_SECONDARY {
                if active?.info.state == .submitted {
                    inputAnchor = cursorAnchor(terminal)
                    if inputContext != .continuation {
                        estimate.reset()
                        echoPending = false
                    }
                    inputContext = .continuation
                    awaitingPrompt = false
                    return
                }
                if active != nil { return }
            }
            if active != nil {
                let start = rowStart(terminal)
                close(terminal, before: start, state: .promptReturned)
                promptAnchor = start
                rightPromptAnchor = nil
            }
            if inputContext == .primary {
                // A-only support may have armed the input while PS1 was still
                // arriving. B supplies the exact end of the final prompt.
                if !estimate.hasInput { inputAnchor = cursorAnchor(terminal) }
            } else {
                armPrompt(terminal, start: promptAnchor, preservingEstimate: preserveEstimate)
            }
            preserveEstimate = false
        case GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START:
            let command = validCommand(event.command)
            if active == nil { open(terminal, command: command, origin: .shell, state: .running) }
            if let block = active {
                if let command { block.info.command = command }
                block.info.origin = .shell
                block.info.state = .running
            }
            inputContext = .none
            awaitingPrompt = true
            pendingPromptKind = nil
            preserveEstimate = false
            redrawingSubmission = false
            estimate.reset()
        case GHOSTTY_SEMANTIC_PROMPT_COMMAND_END:
            if let block = active {
                block.info.origin = .shell
                block.info.exitCode = event.exitCode
                close(terminal, before: cursorAnchor(terminal), state: .finished, atCursor: true)
            }
            inputContext = .none
            promptAnchor = nil
            inputAnchor = nil
            rightPromptAnchor = nil
            pendingPromptKind = nil
            preserveEstimate = false
            redrawingSubmission = false
        default: break
        }
    }

    private func armPrompt(_ terminal: GhosttyTerminal?, start: CommandGridAnchor? = nil,
                           preservingEstimate: Bool = false) {
        guard active == nil, let cursor = cursorAnchor(terminal) else { return }
        promptAnchor = start ?? rowStart(terminal)
        inputAnchor = cursor
        inputContext = .primary
        awaitingPrompt = false
        if !preservingEstimate {
            estimate.reset()
            echoPending = false
        }
    }

    private func rememberPrompt(_ terminal: GhosttyTerminal?, start: CommandGridAnchor) {
        guard let first = start.point(), var last = cursorAnchor(terminal)?.point(), last.x > 0 else { return }
        last.x -= 1
        inferredPrompt = format(terminal, from: first, through: last, limit: 4096)
    }

    private func open(_ terminal: GhosttyTerminal?, command: String?, origin: TerminalCommandOrigin,
                      state: TerminalCommandState) {
        guard let start = promptAnchor ?? rowStart(terminal) else { return }
        let info = TerminalCommandBlockInfo(id: UUID(), command: command,
            startedAt: .now, endedAt: nil, exitCode: nil, origin: origin, state: state)
        let block = Block(info: info, start: start)
        blocks.append(block)
        active = block
        if blocks.count > Self.blockLimit { blocks.removeFirst(blocks.count - Self.blockLimit) }
    }

    private func close(_ terminal: GhosttyTerminal?, before boundary: CommandGridAnchor?, state: TerminalCommandState, atCursor: Bool = false) {
        guard let block = active else { return }
        if isPrimary(terminal), let last = lastOutputPoint(terminal, before: boundary, atCursor: atCursor) {
            block.endSharesRow = boundary?.point()?.y == last.y
            // A hard newline ends the block just before the next row. The
            // last column of the previous row may be padding. A tracked
            // reference to that padding can shrink toward the middle of a
            // reflowed line. Track the boundary instead and resolve its
            // preceding row at the current terminal width.
            block.endBeforeBoundary = !block.endSharesRow
            block.end = block.endBeforeBoundary ? boundary : anchor(terminal, point: last)
            if let first = block.start.point() {
                watchFold(block, from: Int(first.y), through: Int(last.y) - (block.endSharesRow ? 1 : 0),
                          terminal: terminal)
            }
        }
        block.info.endedAt = .now
        block.info.state = state
        record(block)
        active = nil
        inputContext = .none
    }

    private func record(_ block: Block) {
        guard let command = block.info.command else { return }
        history.removeAll { $0.id == block.info.id || $0.text.utf8.elementsEqual(command.utf8) }
        history.insert(TerminalHistoryEntry(id: block.info.id, text: command,
            submittedAt: block.info.startedAt, origin: block.info.origin), at: 0)
        if history.count > Self.historyLimit { history.removeLast(history.count - Self.historyLimit) }
    }

    private func validCommand(_ command: String?) -> String? {
        guard let command, command.utf8.count <= TerminalInputEstimate.byteLimit,
              !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !command.unicodeScalars.contains(where: {
                  ($0.value < 32 && $0.value != 9 && $0.value != 10) ||
                      (127...159).contains($0.value)
              }) else { return nil }
        return command
    }

    private func prune() {
        blocks.removeAll { block in
            let invalid = block.start.point() == nil || (block.end != nil && block.end?.point() == nil)
            if invalid && active === block {
                record(block)
                active = nil
                inputContext = .none
            }
            return invalid
        }
    }

    private func isPrimary(_ terminal: GhosttyTerminal?) -> Bool {
        value(terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, GHOSTTY_TERMINAL_SCREEN_ALTERNATE)
            == GHOSTTY_TERMINAL_SCREEN_PRIMARY
    }

    private func value<T>(_ terminal: GhosttyTerminal?, _ key: GhosttyTerminalData, _ initial: T) -> T {
        var result = initial
        withUnsafeMutablePointer(to: &result) { _ = ghostty_terminal_get(terminal, key, $0) }
        return result
    }

    private func cursorAnchor(_ terminal: GhosttyTerminal?) -> CommandGridAnchor? {
        let x = value(terminal, GHOSTTY_TERMINAL_DATA_CURSOR_X, UInt16(0))
        let y = UInt32(value(terminal, GHOSTTY_TERMINAL_DATA_CURSOR_Y, UInt16(0)))
        return CommandGridAnchor(terminal: terminal, point: .init(tag: GHOSTTY_POINT_TAG_ACTIVE,
            value: .init(coordinate: .init(x: x, y: y))))
    }

    private func anchor(_ terminal: GhosttyTerminal?, point: GhosttyPointCoordinate) -> CommandGridAnchor? {
        CommandGridAnchor(terminal: terminal, point: .init(tag: GHOSTTY_POINT_TAG_SCREEN, value: .init(coordinate: point)))
    }

    private func rowStart(_ terminal: GhosttyTerminal?) -> CommandGridAnchor? {
        guard var point = cursorAnchor(terminal)?.point() else { return nil }
        point.x = 0
        return anchor(terminal, point: point)
    }

    private func ordered(_ first: GhosttyPointCoordinate, _ last: GhosttyPointCoordinate) -> Bool {
        first.y < last.y || (first.y == last.y && first.x <= last.x)
    }

    private func lastOutputPoint(_ terminal: GhosttyTerminal?, before boundary: CommandGridAnchor?, atCursor: Bool = false) -> GhosttyPointCoordinate? {
        guard var point = boundary?.point() else { return nil }
        if atCursor && value(terminal, GHOSTTY_TERMINAL_DATA_CURSOR_PENDING_WRAP, false) { return point }
        if point.x > 0 {
            point.x -= 1
        } else if point.y > 0 {
            point.y -= 1
            point.x = value(terminal, GHOSTTY_TERMINAL_DATA_COLS, UInt16(1)) - 1
        }
        return point
    }

    private func rowFlag(_ terminal: GhosttyTerminal?, row: UInt32, data: GhosttyRowData) -> Bool {
        var ref = GhosttyGridRef()
        var raw: GhosttyRow = 0
        var flag = false
        let point = GhosttyPoint(tag: GHOSTTY_POINT_TAG_SCREEN, value: .init(coordinate: .init(x: 0, y: row)))
        guard ghostty_terminal_grid_ref(terminal, point, &ref) == GHOSTTY_SUCCESS,
              ghostty_grid_ref_row(&ref, &raw) == GHOSTTY_SUCCESS,
              ghostty_row_get(raw, data, &flag) == GHOSTTY_SUCCESS else { return false }
        return flag
    }

    private func promptLine(_ terminal: GhosttyTerminal?) -> (text: String, start: CommandGridAnchor)? {
        guard var last = cursorAnchor(terminal)?.point(), last.x > 0 else { return nil }
        var first = last
        first.x = 0
        for _ in 0..<32 {
            guard first.y > 0, rowFlag(terminal, row: first.y, data: GHOSTTY_ROW_DATA_WRAP_CONTINUATION) else { break }
            first.y -= 1
        }
        last.x -= 1
        guard let text = format(terminal, from: first, through: last, limit: 4096),
              let start = anchor(terminal, point: first) else { return nil }
        return (text, start)
    }

    /// When a command writes no trailing newline, a shell may append the
    /// same prompt to that output line. Match its previously observed cells
    /// to retain the command's output before the prompt.
    private func inferredBoundary(_ terminal: GhosttyTerminal?,
                                  line: (text: String, start: CommandGridAnchor)) -> CommandGridAnchor? {
        if let prompt = inferredPrompt,
           line.text.trimmingCharacters(in: .whitespaces).hasSuffix(prompt.trimmingCharacters(in: .whitespaces)),
           let previousStart = promptAnchor?.point(), let previousInput = inputAnchor?.point(),
           previousStart.y == previousInput.y, previousInput.x > previousStart.x,
           let row = line.start.point(), let cursor = cursorAnchor(terminal)?.point(),
           cursor.y == row.y {
            let oldTrailing = prompt.reversed().prefix { $0 == " " }.count
            let newTrailing = line.text.reversed().prefix { $0 == " " }.count
            let width = Int(previousInput.x - previousStart.x) - oldTrailing + newTrailing
            if width > 0, width <= Int(cursor.x) {
                var first = cursor
                first.x -= UInt16(width)
                var last = cursor
                last.x -= 1
                let expected = prompt.trimmingCharacters(in: .whitespaces)
                if format(terminal, from: first, through: last, limit: 4096)?
                    .trimmingCharacters(in: .whitespaces) == expected {
                    return anchor(terminal, point: first)
                }
            }
        }
        return TerminalPromptRecognizer.matchesReturn(line.text, previous: inferredPrompt) ? line.start : nil
    }

    private func echoedInput(_ terminal: GhosttyTerminal?) -> String? {
        guard let first = inputAnchor?.point(), var last = cursorAnchor(terminal)?.point(),
              first.y <= last.y else { return nil }
        // Read to the end of the soft-wrapped input row, including text after
        // the cursor when the shell's line editor moved left during editing.
        for _ in 0..<64 {
            let total = value(terminal, GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, 0)
            guard Int(last.y) + 1 < total,
                  rowFlag(terminal, row: last.y, data: GHOSTTY_ROW_DATA_WRAP) else { break }
            last.y += 1
        }
        last.x = value(terminal, GHOSTTY_TERMINAL_DATA_COLS, UInt16(1)) - 1
        if let right = rightPromptAnchor?.point(), right.y == last.y, right.x > 0 {
            last.x = right.x - 1
        }
        guard ordered(first, last) else { return nil }
        guard let text = format(terminal, from: first, through: last, limit: TerminalInputEstimate.byteLimit) else { return nil }
        return String(text.dropLast(text.reversed().prefix { $0 == " " || $0 == "\n" }.count))
    }

    private func fingerprint(_ terminal: GhosttyTerminal?, from first: GhosttyPointCoordinate,
                             through last: GhosttyPointCoordinate) -> Int? {
        var selection = GhosttySelection()
        let a = GhosttyPoint(tag: GHOSTTY_POINT_TAG_SCREEN, value: .init(coordinate: first))
        let b = GhosttyPoint(tag: GHOSTTY_POINT_TAG_SCREEN, value: .init(coordinate: last))
        var formatter: GhosttyFormatter?
        guard ghostty_terminal_grid_ref(terminal, a, &selection.start) == GHOSTTY_SUCCESS,
              ghostty_terminal_grid_ref(terminal, b, &selection.end) == GHOSTTY_SUCCESS,
              ghostty_formatter_terminal_new(nil, &formatter, terminal) == GHOSTTY_SUCCESS else { return nil }
        defer { ghostty_formatter_free(formatter) }
        var emit = GHOSTTY_FORMATTER_FORMAT_VT
        var extras: GhosttyFormatterExtras = 0
        var trim = false
        guard ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_EMIT, &emit) == GHOSTTY_SUCCESS,
              ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_EXTRAS, &extras) == GHOSTTY_SUCCESS,
              ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_TRIM, &trim) == GHOSTTY_SUCCESS,
              ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_SELECTION, &selection) == GHOSTTY_SUCCESS
        else { return nil }
        var hasher = Hasher()
        let status = withUnsafeMutablePointer(to: &hasher) { pointer in
            ghostty_formatter_format(formatter, GhosttyWriter(write: { context, bytes, count in
                guard let context else { return false }
                let hash = context.assumingMemoryBound(to: Hasher.self)
                for byte in UnsafeBufferPointer(start: bytes, count: count) { hash.pointee.combine(byte) }
                return true
            }, userdata: UnsafeMutableRawPointer(pointer)))
        }
        return status == GHOSTTY_SUCCESS ? hasher.finalize() : nil
    }

    private func format(_ terminal: GhosttyTerminal?, from first: GhosttyPointCoordinate,
                        through last: GhosttyPointCoordinate, limit: Int) -> String? {
        var selection = GhosttySelection()
        let a = GhosttyPoint(tag: GHOSTTY_POINT_TAG_SCREEN, value: .init(coordinate: first))
        let b = GhosttyPoint(tag: GHOSTTY_POINT_TAG_SCREEN, value: .init(coordinate: last))
        guard ghostty_terminal_grid_ref(terminal, a, &selection.start) == GHOSTTY_SUCCESS,
              ghostty_terminal_grid_ref(terminal, b, &selection.end) == GHOSTTY_SUCCESS else { return nil }
        var formatter: GhosttyFormatter?
        guard ghostty_formatter_terminal_new(nil, &formatter, terminal) == GHOSTTY_SUCCESS else { return nil }
        defer { ghostty_formatter_free(formatter) }
        var unwrap = true
        guard ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrap) == GHOSTTY_SUCCESS,
              ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_SELECTION, &selection) == GHOSTTY_SUCCESS else { return nil }
        var count = 0
        let probe = ghostty_formatter_format_buf(formatter, nil, 0, &count)
        if probe == GHOSTTY_SUCCESS && count == 0 { return "" }
        guard probe == GHOSTTY_OUT_OF_SPACE, count <= limit else { return nil }
        var bytes = [UInt8](repeating: 0, count: count)
        guard ghostty_formatter_format_buf(formatter, &bytes, bytes.count, &count) == GHOSTTY_SUCCESS else { return nil }
        return String(decoding: bytes.prefix(count), as: UTF8.self)
    }
}
