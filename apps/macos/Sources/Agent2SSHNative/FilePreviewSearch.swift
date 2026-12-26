import Foundation

/// Literal, case-insensitive matches in the same UTF-16 coordinates AppKit
/// uses. Queries may contain spaces, emoji or regular expression punctuation.
struct FilePreviewMatches {
    let ranges: [NSRange]
    private(set) var current: Int?

    init(ranges: [NSRange] = []) {
        self.ranges = ranges
        self.current = ranges.isEmpty ? nil : 0
    }

    var selected: NSRange? { current.map { ranges[$0] } }

    mutating func move(forward: Bool) {
        guard let current else { return }
        self.current = (current + (forward ? 1 : ranges.count - 1)) % ranges.count
    }

    static func scan(_ text: String, query: String) throws -> [NSRange] {
        guard !query.isEmpty else { return [] }
        let text = text as NSString
        var ranges: [NSRange] = []
        var offset = 0
        while offset < text.length {
            if ranges.count & 0xFF == 0 { try Task.checkCancellation() }
            let remainder = NSRange(location: offset, length: text.length - offset)
            let match = text.range(of: query, options: [.caseInsensitive], range: remainder)
            guard match.location != NSNotFound, match.length > 0 else { break }
            ranges.append(match)
            offset = NSMaxRange(match)
        }
        try Task.checkCancellation()
        return ranges
    }
}
