import Foundation

struct DaemonEvent: Decodable, Identifiable {
    struct Details: Decodable {
        let id: String?
        let host: String?
        let source: String?
        let command: String?
        let commandPreview: String?
        let reason: String?
        let status: String?
        let mode: String?
        let exitCode: Int?
        let limit: Int?
        let current: Int?
        let scope: String?
    }

    let id: String
    let eventType: String
    let timestamp: String?
    let data: Details?

    private enum CodingKeys: String, CodingKey { case id, eventType, timestamp, data }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        eventType = try values.decode(String.self, forKey: .eventType)
        timestamp = try? values.decode(String.self, forKey: .timestamp)
        data = try? values.decode(Details.self, forKey: .data)
    }
}

/// Frames use a blank line, including between consecutive agent2ssh events.
/// URLSession's AsyncBytes.lines omits empty lines.
struct EventStreamParser {
    private var line = [UInt8]()
    private var event = ""
    private var data = [String]()
    private var skipLF = false
    private var firstLine = true
    private var frameBytes = 0

    mutating func consume(_ byte: UInt8) throws -> DaemonEvent? {
        if skipLF {
            skipLF = false
            if byte == 10 { return nil }
        }
        frameBytes += 1
        guard frameBytes <= 1_048_576 else { throw DaemonError(message: "The daemon event frame is too large.") }
        guard byte == 10 || byte == 13 else {
            line.append(byte)
            return nil
        }
        skipLF = byte == 13
        defer { line.removeAll(keepingCapacity: true) }
        let bytes = firstLine && line.starts(with: [0xEF, 0xBB, 0xBF]) ? line.dropFirst(3) : line[...]
        firstLine = false
        if bytes.isEmpty {
            defer {
                event = ""
                data.removeAll()
                frameBytes = 0
            }
            guard event == "agent2ssh", !data.isEmpty else { return nil }
            return try Daemon.decode(DaemonEvent.self, from: Data(data.joined(separator: "\n").utf8))
        }
        if bytes.first == 58 { return nil }
        let text = String(decoding: bytes, as: UTF8.self)
        let colon = text.firstIndex(of: ":") ?? text.endIndex
        let field = text[..<colon]
        var value = colon == text.endIndex ? text[text.endIndex...] : text[text.index(after: colon)...]
        if value.first == " " { value = value.dropFirst() }
        if field == "event" { event = String(value) }
        if field == "data" { data.append(String(value)) }
        return nil
    }
}

struct RecentEvents {
    private var ids = Set<String>()
    private var order = [String]()
    private let capacity: Int

    init(capacity: Int = 256) { self.capacity = capacity }

    mutating func insert(_ id: String) -> Bool {
        guard ids.insert(id).inserted else { return false }
        order.append(id)
        if order.count > capacity { ids.remove(order.removeFirst()) }
        return true
    }
}
