import Foundation

enum BinaryFileRangeKind: String, CaseIterable, Identifiable {
    case bytes, lines, tailBytes, tailLines

    var id: String { rawValue }
    var title: String {
        switch self {
        case .bytes: L("字节范围")
        case .lines: L("行范围")
        case .tailBytes: L("尾部字节")
        case .tailLines: L("尾部行")
        }
    }

    var isTail: Bool { self == .tailBytes || self == .tailLines }
}

struct BinaryFileRange: Equatable, Sendable {
    static let maxReadBytes = RemoteEditorLimits.maxBytes

    let kind: BinaryFileRangeKind
    let start: UInt64
    let count: Int
    let budget: Int

    func request(for target: RemoteEditorTarget) -> RemoteSFTPReadRequest {
        RemoteSFTPReadRequest(
            host: target.host, path: target.path,
            offset: kind == .bytes ? start : 0, maxBytes: budget,
            timeoutSecs: Int(RemoteEditorLimits.requestTimeout), expectedRoute: target.routePayload,
            tailBytes: kind == .tailBytes ? UInt64(count) : nil,
            tailLines: kind == .tailLines ? count : nil,
            startLine: kind == .lines ? start : nil,
            lineCount: kind == .lines ? count : nil)
    }

    func next(after page: BinaryFileReadPage) -> Self? {
        guard !kind.isTail, !page.bytes.isEmpty,
              page.size.map({ page.next < $0 }) ?? page.truncated else { return nil }
        // A clipped long line has no next line number yet. Continue at its
        // exact next byte instead of discarding that line's unread suffix.
        if kind == .lines, !page.truncated {
            let lines = UInt64(page.bytes.filter { $0 == 10 }.count)
            let (nextLine, overflow) = start.addingReportingOverflow(lines)
            if lines > 0, !overflow {
                return Self(kind: .lines, start: nextLine, count: count, budget: budget)
            }
        }
        guard page.next <= UInt64.max - UInt64(budget) else { return nil }
        return Self(kind: .bytes, start: page.next, count: budget, budget: budget)
    }
}

struct BinaryFileReadPage: Equatable, Sendable {
    let bytes: Data
    let offset: UInt64
    let next: UInt64
    let size: UInt64?
    let modified: UInt64?
    let truncated: Bool
    let sha256: String

    init(wire: RemoteSFTPReadWire, requested: RemoteSFTPReadRequest) throws {
        guard wire.path.utf8.elementsEqual(requested.path.utf8), wire.encoding == "base64",
              let bytes = Data(base64Encoded: wire.contentBase64),
              bytes.count <= requested.maxBytes, wire.nextOffset >= wire.offset,
              wire.nextOffset - wire.offset == UInt64(bytes.count),
              requested.startLine != nil || requested.tailBytes != nil || requested.tailLines != nil
                || wire.offset == requested.offset,
              wire.size.map({ wire.nextOffset <= $0 || (bytes.isEmpty && wire.offset == requested.offset) }) ?? true
        else {
            throw DaemonError(message: L("文件分段回执与请求不一致。"), kind: .diagnostic)
        }
        let digest = RemoteTextEncoding.sha256Hex(bytes)
        guard digest.caseInsensitiveCompare(wire.sha256) == .orderedSame else {
            throw DaemonError(message: L("读取内容哈希与回执不一致，已丢弃本次读取结果。"), kind: .diagnostic)
        }
        self.bytes = bytes
        offset = wire.offset
        next = wire.nextOffset
        size = wire.size
        modified = wire.modifiedUnix
        truncated = wire.truncated
        sha256 = digest
    }

    func matchesVersion(of page: Self) -> Bool {
        size == page.size && modified == page.modified
    }

    func follows(_ previous: Self) -> Bool {
        offset == previous.next && matchesVersion(of: previous)
    }

    func text(carry: Data = Data()) -> BinaryFilePageText? {
        var bytes = carry + self.bytes
        var omitted = 0
        if offset > 0 && carry.isEmpty {
            omitted = bytes.prefix(3).prefix { (0x80...0xBF).contains($0) }.count
            bytes.removeFirst(omitted)
        }
        if let text = BinaryFilePageText.safeText(bytes) {
            return BinaryFilePageText(value: text, omittedPrefix: omitted, carry: Data())
        }
        // Remove only a plausible incomplete UTF-8 scalar at the page end.
        // Four-byte scalars can leave up to three bytes at that boundary.
        guard size.map({ next < $0 }) ?? truncated, !bytes.isEmpty else { return nil }
        for count in 1...min(3, bytes.count) {
            let tail = Array(bytes.suffix(count))
            guard tail.count == count, let lead = tail.first else { continue }
            let length: Int
            switch lead {
            case 0xC2...0xDF: length = 2
            case 0xE0...0xEF: length = 3
            case 0xF0...0xF4: length = 4
            default: continue
            }
            guard count < length, tail.dropFirst().allSatisfy({ (0x80...0xBF).contains($0) }),
                  let text = BinaryFilePageText.safeText(Data(bytes.dropLast(count))) else { continue }
            return BinaryFilePageText(value: text, omittedPrefix: omitted, carry: Data(tail))
        }
        return nil
    }
}

struct BinaryFilePageText: Equatable, Sendable {
    let value: String
    let omittedPrefix: Int
    let carry: Data

    static func safeText(_ bytes: Data) -> String? {
        guard let value = String(data: bytes, encoding: .utf8),
              value.unicodeScalars.allSatisfy({
                  $0 == "\t" || $0 == "\n" || $0 == "\r" || !CharacterSet.controlCharacters.contains($0)
              }) else { return nil }
        return value
    }
}
