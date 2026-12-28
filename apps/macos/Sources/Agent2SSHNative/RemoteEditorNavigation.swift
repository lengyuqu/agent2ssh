import Foundation

struct RemoteEditorPosition: Equatable {
    let line: Int
    let column: Int
}

/// Logical line starts in TextKit's UTF-16 coordinates. Repair only the
/// edited span and its edges, where an edit can join or split a CRLF pair.
struct RemoteEditorLineIndex {
    private var starts = [0]
    private var columnAnchor: (lineStart: Int, offset: Int, column: Int)?

    init(_ text: NSString) {
        starts.append(contentsOf: Self.lineStarts(in: text, from: 1, through: text.length))
    }

    var lineCount: Int { starts.count }

    func location(ofLine line: Int) -> Int? {
        guard (1...starts.count).contains(line) else { return nil }
        return starts[line - 1]
    }

    mutating func applyEdit(in text: NSString, range: NSRange, changeInLength delta: Int) {
        let first = max(1, range.location)
        let oldLast = NSMaxRange(range) - delta + 1
        let lower = upperBound(first - 1)
        let upper = upperBound(oldLast)
        let replacements = Self.lineStarts(in: text, from: first, through: min(text.length, NSMaxRange(range) + 1))
        starts.replaceSubrange(lower..<upper, with: replacements)
        if delta != 0 {
            for index in (lower + replacements.count)..<starts.count {
                starts[index] += delta
            }
        }
        if let columnAnchor, range.location <= columnAnchor.offset { self.columnAnchor = nil }
    }

    mutating func position(in text: NSString, at location: Int) -> RemoteEditorPosition {
        let offset = max(0, min(location, text.length))
        let line = upperBound(offset)
        let lineStart = starts[line - 1]
        // NSString may treat the LF as its own composed sequence. A caret
        // inside CRLF still belongs at the end of the preceding line.
        let contentOffset: Int
        if offset > lineStart, offset < text.length,
           text.character(at: offset - 1) == 13, text.character(at: offset) == 10 {
            contentOffset = offset - 1
        } else if offset < text.length {
            contentOffset = max(lineStart, text.rangeOfComposedCharacterSequence(at: offset).location)
        } else {
            contentOffset = offset
        }
        var anchor = (lineStart: lineStart, offset: lineStart, column: 1)
        if let columnAnchor, columnAnchor.lineStart == lineStart, columnAnchor.offset <= contentOffset {
            anchor = columnAnchor
        }
        // A checkpoint behind the caret keeps moves and ordinary typing in a
        // very long line from repeatedly counting its full grapheme prefix.
        if contentOffset - anchor.offset >= 1024 {
            let checkpoint = text.rangeOfComposedCharacterSequence(at: contentOffset - 512).location
            anchor.column += text.substring(with: NSRange(location: anchor.offset, length: checkpoint - anchor.offset)).count
            anchor.offset = checkpoint
            columnAnchor = anchor
        }
        let suffix = text.substring(with: NSRange(location: anchor.offset, length: contentOffset - anchor.offset))
        return RemoteEditorPosition(line: line, column: anchor.column + suffix.count)
    }

    private func upperBound(_ offset: Int) -> Int {
        var lower = 0
        var upper = starts.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if starts[middle] <= offset { lower = middle + 1 } else { upper = middle }
        }
        return lower
    }

    private static func lineStarts(in text: NSString, from first: Int, through last: Int) -> [Int] {
        guard first <= last else { return [] }
        var result: [Int] = []
        let capacity = min(4096, last - first + 1)
        withUnsafeTemporaryAllocation(of: UInt16.self, capacity: capacity) { buffer in
            var from = first - 1
            while from < last {
                let size = min(capacity, last - from)
                text.getCharacters(buffer.baseAddress!, range: NSRange(location: from, length: size))
                for index in 0..<size {
                    let offset = from + index + 1
                    switch buffer[index] {
                    case 0x0A, 0x2028, 0x2029:
                        result.append(offset)
                    case 0x0D:
                        let followedByLF = offset < text.length &&
                            (index + 1 < size ? buffer[index + 1] : text.character(at: offset)) == 0x0A
                        if !followedByLF { result.append(offset) }
                    default:
                        break
                    }
                }
                from += size
            }
        }
        return result
    }
}
