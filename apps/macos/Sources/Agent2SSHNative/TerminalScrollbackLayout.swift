import Foundation

struct TerminalCommandSpan {
    let id: UUID
    let rows: ClosedRange<Int>
    let lastFoldableRow: Int?
}

struct TerminalCommandRange {
    let id: UUID
    let firstRow: Int
    let lastRow: Int
    let headerRow: Int?
    let foldState: TerminalCommandFoldState?
}

enum TerminalCommandFoldState: Equatable {
    case expanded
    case folded(hiddenRows: Int)
}

/// Map the visible rows back to Ghostty's screen coordinates. A fold keeps
/// the command's first row. The rest of the owned rows consume no space.
struct TerminalScrollbackLayout {
    let total: Int
    let height: Int
    let rawTop: Int
    let spans: [TerminalCommandSpan]
    let hidden: [ClosedRange<Int>]
    let foldStates: [UUID: TerminalCommandFoldState]
    private let visibleCount: Int

    init(total: Int, height: Int, rawTop: Int, spans: [TerminalCommandSpan],
         folded: Set<UUID>, foldBefore cursorRow: Int = Int.max) {
        self.total = total
        self.height = height
        self.rawTop = rawTop
        self.spans = spans
        var hidden: [ClosedRange<Int>] = []
        var states: [UUID: TerminalCommandFoldState] = [:]
        let ordered = spans.sorted { $0.rows.lowerBound < $1.rows.lowerBound }
        for (index, span) in ordered.enumerated() {
            let first = span.rows.lowerBound + 1
            guard let end = span.lastFoldableRow else { continue }
            let last = index + 1 < ordered.count ? min(end, ordered[index + 1].rows.lowerBound - 1) : end
            guard first <= last else { continue }
            let body = first...last
            guard last < cursorRow else { continue }
            if folded.contains(span.id) {
                hidden.append(body)
                states[span.id] = .folded(hiddenRows: last - first + 1)
            } else {
                states[span.id] = .expanded
            }
        }
        self.hidden = hidden
        foldStates = states
        visibleCount = total - hidden.reduce(0) { $0 + $1.count }
    }

    var isAtBottom: Bool { rawTop == max(0, total - height) }
    var bottom: Int { max(0, visibleCount - height) }
    var top: Int { isAtBottom ? bottom : min(bottom, visibleRow(for: rawTop)) }

    func visibleRow(for raw: Int) -> Int {
        var removed = 0
        for range in hidden {
            if raw < range.lowerBound { break }
            if raw <= range.upperBound { return range.lowerBound - 1 - removed }
            removed += range.count
        }
        return raw - removed
    }

    func rawRow(for visible: Int) -> Int {
        var raw = visible
        for range in hidden {
            if raw < range.lowerBound { break }
            raw += range.count
        }
        return raw
    }

    var screenRows: [Int] {
        let first = top
        return (first..<min(first + height, visibleCount)).map(rawRow(for:))
    }

    func commandRanges(in screenRows: [Int]) -> [TerminalCommandRange] {
        spans.compactMap { span in
            guard let first = screenRows.firstIndex(where: span.rows.contains),
                  let last = screenRows.lastIndex(where: span.rows.contains) else { return nil }
            return TerminalCommandRange(id: span.id, firstRow: first, lastRow: last,
                headerRow: screenRows[first] == span.rows.lowerBound ? first : nil,
                foldState: foldStates[span.id])
        }
    }
}
