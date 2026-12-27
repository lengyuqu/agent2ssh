import Foundation
internal import CYaml
import Yams

/// The editor retains the original YAML. The daemon receives its expanded JSON tree.
enum PlaybookYAML {
    /// What a YAML parse produced.
    struct Parsed: Equatable, Sendable {
        /// The document tree.
        let document: PlaybookDocument
        /// The text to put back in the editor — the input, when it is unchanged.
        let text: String
    }

    enum Failure: LocalizedError, Equatable {
        /// The text is not valid YAML. `line`/`column` are 1-based when known.
        case syntax(line: Int?, column: Int?, reason: String)
        /// Valid YAML, but not a shape the playbook model can hold.
        case shape(reason: String)
        /// Valid and representable, but re-emitting it would change it.
        case lossy(reason: String)

        var errorDescription: String? {
            switch self {
            case .syntax(let line, let column, let reason):
                if let line, let column {
                    return L("YAML 第 \(line) 行第 \(column) 列有语法错误：\(reason)")
                }
                if let line {
                    return L("YAML 第 \(line) 行有语法错误：\(reason)")
                }
                return L("YAML 语法错误：\(reason)")
            case .shape(let reason):
                return L("这个 YAML 不是可用的剧本结构：\(reason)")
            case .lossy(let reason):
                return L("无法无损转换，已保留原文：\(reason)")
            }
        }

        var line: Int? {
            if case .syntax(let line, _, _) = self { return line }
            return nil
        }
    }

    // MARK: - YAML → document

    static func parse(_ text: String) throws -> Parsed {
        let raw = try Reader.read(text)
        guard case .object = raw else {
            throw Failure.shape(reason: L("顶层必须是键值映射（例如 name: 我的剧本）。"))
        }
        return Parsed(document: PlaybookDocument(raw: raw), text: text)
    }

    // MARK: - Document → YAML

    /// Render a document as YAML text.
    ///
    /// Strings are emitted double-quoted on purpose. Yams' plain style leaves
    /// `123`, `true`, `null` and `~` looking like strings while they parse back as
    /// other types; the double-quoted style was measured to round-trip every case
    /// this editor can hold, including Chinese text, tabs, `{{placeholders}}` and
    /// multi-line commands. It is more verbose than a hand-written file and never
    /// ambiguous, which is the right trade for a generated view.
    static func render(_ document: PlaybookDocument) throws -> String {
        let node = try node(from: document.raw)
        do {
            return try Yams.serialize(node: node, allowUnicode: true)
        } catch {
            throw Failure.lossy(reason: L("无法生成 YAML：\(error.localizedDescription)"))
        }
    }

    /// The exact YAML text for a draft.
    static func render(_ draft: PlaybookDraft) throws -> String {
        try render(draft.document)
    }

    private static func node(from value: JSONValue) throws -> Node {
        switch value {
        case .null:
            // A null is only reachable for an optional field with no value; the
            // editor removes those keys instead of writing `null`, so an explicit
            // null here means the document really held one.
            return Node("null", Tag(.null), .plain)
        case .bool(let flag):
            return Node(flag ? "true" : "false", Tag(.bool), .plain)
        case .int(let number):
            return Node(String(number), Tag(.int), .plain)
        case .double(let number):
            return Node(renderDouble(number), Tag(.float), .plain)
        case .string(let text):
            return Node(text, Tag(.str), .doubleQuoted)
        case .array(let items):
            return Node(try items.map { try node(from: $0) })
        case .object(let object):
            // Sorted keys, so the same document always renders identically. The
            // user's own ordering is not information the JSON tree carries.
            let pairs = try JSONValue.sortedKeys(object).map { key in
                (Node(key, Tag(.str), .doubleQuoted), try node(from: object[key]!))
            }
            return Node(pairs)
        }
    }

    /// `Double`'s own description is what JSON would show, and `2.0` must not
    /// become `2` (that would change an int on the next read).
    private static func renderDouble(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 1e15 {
            return String(format: "%.1f", value)
        }
        return String(value)
    }

}

private extension PlaybookYAML {
    /// Yams' composer replaces aliases with their targets and drops the reference's
    /// location. Read events from the libyaml already bundled with Yams so the
    /// expansion budget and diagnostics can be applied at each reference.
    final class Reader {
        private static let sourceLimit = 1_048_576
        private static let nodeLimit = 32_768
        private static let textLimit = 4_194_304
        private static let depthLimit = 64

        private let parser: UnsafeMutablePointer<yaml_parser_t>
        private var anchors: [String: Value] = [:]
        private var openAnchors: Set<String> = []
        private var remainingNodes = Reader.nodeLimit
        private var remainingText = Reader.textLimit

        private init(_ parser: UnsafeMutablePointer<yaml_parser_t>) {
            self.parser = parser
        }

        static func read(_ text: String) throws -> JSONValue {
            guard !text.isEmpty else { throw Failure.shape(reason: L("内容为空。")) }
            guard text.utf8.count <= sourceLimit else {
                throw Failure.shape(reason: L("YAML 原文超过 1 MiB。"))
            }
            return try Data(text.utf8).withUnsafeBytes { bytes in
                var parser = yaml_parser_t()
                guard yaml_parser_initialize(&parser) != 0 else {
                    throw Failure.syntax(line: nil, column: nil, reason: L("无法初始化 YAML 解析器。"))
                }
                defer { yaml_parser_delete(&parser) }
                return try withUnsafeMutablePointer(to: &parser) { pointer in
                    let input = bytes.bindMemory(to: UInt8.self)
                    yaml_parser_set_input_string(pointer, input.baseAddress, input.count)
                    return try Reader(pointer).document()
                }
            }
        }

        private func document() throws -> JSONValue {
            _ = try next() // stream start
            let start = try next()
            guard start.type != YAML_STREAM_END_EVENT else {
                throw Failure.shape(reason: L("内容为空。"))
            }
            let root = try read(try next(), depth: 1)
            _ = try next() // document end
            let end = try next()
            guard end.type == YAML_STREAM_END_EVENT else {
                throw end.failure(L("一个剧本只能包含一份 YAML 文档。"))
            }
            return root.json
        }

        /// Track a conservative cost for each expanded value. Merge operands count
        /// even when some of their keys are overridden, so merge work is bounded too.
        private struct Cost {
            var nodes = 1
            var textBytes = 0
            var depth = 1

            mutating func addChild(_ child: Cost) {
                nodes += child.nodes
                textBytes += child.textBytes
                depth = max(depth, child.depth + 1)
            }
        }

        private struct Value {
            let json: JSONValue
            var cost = Cost()
            var key: String?
            var isMerge = false
        }

        private func read(_ event: Event, depth: Int) throws -> Value {
            guard depth <= Self.depthLimit else { throw expansionError(event) }

            if event.type == YAML_ALIAS_EVENT {
                let name = event.aliasName
                if openAnchors.contains(name) {
                    throw event.failure(L("YAML 别名 *\(name) 形成循环引用。"))
                }
                guard let target = anchors[name] else {
                    throw event.failure(L("YAML 别名 *\(name) 引用了未定义的锚点。"))
                }
                guard depth + target.cost.depth - 1 <= Self.depthLimit else {
                    throw expansionError(event)
                }
                try consume(target.cost, at: event)
                return target
            }

            let anchor = event.anchorName
            if let anchor {
                guard anchors[anchor] == nil, openAnchors.insert(anchor).inserted else {
                    throw event.failure(L("YAML 锚点 &\(anchor) 重复定义。"))
                }
            }

            let value: Value
            switch event.type {
            case YAML_SCALAR_EVENT:
                value = try scalar(event)
                try consume(value.cost, at: event)
            case YAML_SEQUENCE_START_EVENT:
                try event.checkCollectionTag(.seq)
                try consume(Cost(), at: event)
                value = try sequence(depth: depth)
            case YAML_MAPPING_START_EVENT:
                try event.checkCollectionTag(.map)
                try consume(Cost(), at: event)
                value = try mapping(depth: depth)
            default:
                throw event.failure(L("预期 YAML 值。"))
            }

            if let anchor {
                openAnchors.remove(anchor)
                anchors[anchor] = value
            }
            return value
        }

        private func sequence(depth: Int) throws -> Value {
            var items: [JSONValue] = []
            var cost = Cost()
            var event = try next()
            while event.type != YAML_SEQUENCE_END_EVENT {
                let item = try read(event, depth: depth + 1)
                items.append(item.json)
                cost.addChild(item.cost)
                event = try next()
            }
            return Value(json: .array(items), cost: cost)
        }

        private func mapping(depth: Int) throws -> Value {
            var fields: [String: JSONValue] = [:]
            var inherited: [String: JSONValue] = [:]
            var sawMerge = false
            var cost = Cost()
            var event = try next()
            while event.type != YAML_MAPPING_END_EVENT {
                let key = try read(event, depth: depth + 1)
                guard let name = key.key else {
                    throw event.failure(L("映射的键必须是文本。"))
                }
                let valueEvent = try next()
                let value = try read(valueEvent, depth: depth + 1)
                if key.isMerge {
                    guard !sawMerge else {
                        throw event.failure(L("键「\(name)」出现了不止一次。"))
                    }
                    sawMerge = true
                    inherited = try mergedFields(value.json, at: valueEvent)
                } else {
                    guard fields.updateValue(value.json, forKey: name) == nil else {
                        throw event.failure(L("键「\(name)」出现了不止一次。"))
                    }
                }
                cost.addChild(key.cost)
                cost.addChild(value.cost)
                event = try next()
            }
            inherited.merge(fields) { _, explicit in explicit }
            return Value(json: .object(inherited), cost: cost)
        }

        private func mergedFields(_ value: JSONValue, at event: Event) throws -> [String: JSONValue] {
            var result: [String: JSONValue] = [:]
            for operand in value.arrayValue ?? [value] {
                guard let fields = operand.objectValue else {
                    throw event.failure(L("YAML 合并键 << 的值必须是映射或映射列表。"))
                }
                // The first mapping in a YAML merge sequence takes precedence.
                result.merge(fields) { first, _ in first }
            }
            return result
        }

        private func scalar(_ event: Event) throws -> Value {
            let data = event.data.data.scalar
            let buffer = UnsafeBufferPointer(start: data.value, count: data.length)
            let text = String(decoding: buffer, as: UTF8.self)
            let explicit = Event.string(data.tag)
            let tag = explicit.map(Tag.Name.init(rawValue:))
                ?? (data.style == YAML_PLAIN_SCALAR_STYLE ? Tag.Name(rawValue: Node(text).tag.rawValue) : .str)
            let json: JSONValue
            switch tag {
            case .null: json = .null
            case .bool:
                guard let flag = Node(text, Tag(.bool)).bool else {
                    throw event.failure(L("YAML 布尔值无效。"))
                }
                json = .bool(flag)
            case .int:
                if let number = Int(text) { json = .int(number) }
                else if explicit == nil { json = .string(text) }
                else { throw event.failure(L("YAML 整数超出范围或格式无效。")) }
            case .float:
                if let number = Double(text), number.isFinite { json = .double(number) }
                else if explicit == nil { json = .string(text) }
                else { throw event.failure(L("YAML 小数必须是有限数值。")) }
            case .str, .merge, .nonSpecific: json = .string(text)
            default:
                guard explicit == nil else {
                    throw event.failure(L("剧本 YAML 无法保留标记 \(tag.rawValue)。"))
                }
                json = .string(text)
            }
            return Value(json: json, cost: Cost(textBytes: text.utf8.count), key: text, isMerge: tag == .merge)
        }

        private func consume(_ cost: Cost, at event: Event) throws {
            remainingNodes -= cost.nodes
            remainingText -= cost.textBytes
            guard remainingNodes >= 0, remainingText >= 0 else { throw expansionError(event) }
        }

        private func expansionError(_ event: Event) -> Failure {
            event.failure(L("YAML 展开超过限制（32,768 个节点、4 MiB 文本或 64 层深度）。"))
        }

        private func next() throws -> Event {
            let event = Event()
            guard yaml_parser_parse(parser, &event.data) != 0 else {
                let state = parser.pointee
                let mark = state.context == nil ? state.problem_mark : state.context_mark
                let reason = state.problem.map { String(cString: $0) } ?? L("无法读取 YAML。")
                throw Failure.syntax(line: mark.line + 1, column: mark.column + 1, reason: reason)
            }
            return event
        }

        private final class Event {
            var data = yaml_event_t()
            deinit { yaml_event_delete(&data) }

            var type: yaml_event_type_t { data.type }
            var aliasName: String { Self.string(data.data.alias.anchor) ?? "" }

            var anchorName: String? {
                switch type {
                case YAML_SCALAR_EVENT: Self.string(data.data.scalar.anchor)
                case YAML_SEQUENCE_START_EVENT: Self.string(data.data.sequence_start.anchor)
                case YAML_MAPPING_START_EVENT: Self.string(data.data.mapping_start.anchor)
                default: nil
                }
            }

            func checkCollectionTag(_ expected: Tag.Name) throws {
                let pointer = type == YAML_SEQUENCE_START_EVENT
                    ? data.data.sequence_start.tag : data.data.mapping_start.tag
                if let tag = Self.string(pointer), tag != expected.rawValue, tag != "!" {
                    throw failure(L("剧本 YAML 无法保留标记 \(tag)。"))
                }
            }

            func failure(_ reason: String) -> Failure {
                .syntax(line: data.start_mark.line + 1, column: data.start_mark.column + 1, reason: reason)
            }

            static func string(_ bytes: UnsafePointer<UInt8>?) -> String? {
                bytes.map { String(decodingCString: $0, as: UTF8.self) }
            }
        }
    }
}
