import Foundation
import Yams

/// Form ⇄ YAML for one playbook.
///
/// The conversion is deliberately **lossless or refused**. The editor's promise
/// is that a save never silently drops a field, and YAML is the surface where
/// that promise is easiest to break: a key the form does not model, a scalar the
/// emitter would requote, a number that would come back as a string. So this
/// type round-trips through Yams `Node`s (which keep every scalar's style and
/// every unknown key) and reports a refusal, with a line and column, rather than
/// producing text that means something different.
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

    /// Parse the editor's YAML into a document.
    ///
    /// The input is parsed, then **re-emitted and re-parsed** to prove the tree
    /// survives a round trip. Text that fails that check is refused instead of
    /// being loaded, because loading it is the step that would let a later save
    /// overwrite the original.
    static func parse(_ text: String) throws -> Parsed {
        let node: Node
        do {
            guard let composed = try Yams.compose(yaml: text) else {
                throw Failure.shape(reason: L("内容为空。"))
            }
            node = composed
        } catch let error as Failure {
            throw error
        } catch {
            throw syntaxFailure(error)
        }
        // Yams resolves aliases while composing, so by the time the tree exists
        // an `*alias` is indistinguishable from the mapping it pointed at — and
        // re-emitting it would duplicate that mapping in the user's file. The
        // tokens are therefore detected in the text, before parsing.
        if let anchor = firstAnchorOrAlias(in: text) {
            throw Failure.shape(reason: L("YAML 锚点与别名（\(anchor)）不支持，请展开后再编辑。"))
        }
        let raw = try value(from: node)
        guard case .object = raw else {
            throw Failure.shape(reason: L("顶层必须是键值映射（例如 name: 我的剧本）。"))
        }
        // Prove the tree survives: emit it, read it back, compare.
        do {
            let emitted = try Yams.serialize(node: node, allowUnicode: true)
            if let again = try Yams.compose(yaml: emitted) {
                let second = try value(from: again)
                if second != raw {
                    throw Failure.lossy(reason: L("重新生成 YAML 后内容发生变化，已保留原文。"))
                }
            } else {
                throw Failure.lossy(reason: L("重新生成 YAML 后无法再解析，已保留原文。"))
            }
        } catch let error as Failure {
            throw error
        } catch {
            throw Failure.lossy(reason: L("重新生成 YAML 失败：\(error.localizedDescription)"))
        }
        return Parsed(document: PlaybookDocument(raw: raw), text: text)
    }

    /// Convert a Yams node into the same JSON tree the daemon sends.
    ///
    /// Scalar resolution uses the node's *own* tag, so `default: "123"` stays a
    /// string and `required: true` stays a bool — the two cases where a naive
    /// `String(describing:)` would rewrite a value.
    static func value(from node: Node) throws -> JSONValue {
        switch node {
        case .scalar(let scalar):
            return scalarValue(scalar, tag: node.tag.rawValue)
        case .sequence(let sequence):
            return .array(try sequence.map(value(from:)))
        case .mapping(let mapping):
            var object: [String: JSONValue] = [:]
            for (key, valueNode) in mapping {
                guard let key = key.string else {
                    throw Failure.shape(reason: L("映射的键必须是文本。"))
                }
                // A duplicate key is a real ambiguity: which one wins is an
                // emitter detail, and picking one silently is a data loss.
                if object[key] != nil {
                    throw Failure.shape(reason: L("键「\(key)」出现了不止一次。"))
                }
                object[key] = try value(from: valueNode)
            }
            return .object(object)
        case .alias:
            throw Failure.shape(reason: L("YAML 别名（* / &）不支持，请展开后再编辑。"))
        }
    }

    /// A scalar's value, decided by its **resolved tag** rather than its text.
    ///
    /// This is what keeps `default: "123"` a string and `required: true` a bool.
    /// Guessing from the text would rewrite both, and a default that comes back as
    /// a number is a different playbook.
    private static func scalarValue(_ scalar: Node.Scalar, tag: String) -> JSONValue {
        let text = scalar.string
        switch tag {
        case Tag.Name.null.rawValue: return .null
        case Tag.Name.bool.rawValue:
            switch text.lowercased() {
            case "true", "yes", "on": return .bool(true)
            case "false", "no", "off": return .bool(false)
            default: return .string(text)
            }
        case Tag.Name.int.rawValue:
            if let value = Int(text) { return .int(value) }
            return .string(text)
        case Tag.Name.float.rawValue:
            if let value = Double(text) { return .double(value) }
            return .string(text)
        default:
            return .string(text)
        }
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
        let node = try node(from: document.raw, isTopLevel: true)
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

    private static func node(from value: JSONValue, isTopLevel: Bool = false) throws -> Node {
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

    // MARK: - Errors

    /// `line N, column M` inside a Yams message, when it names one.
    ///
    /// Yams writes two positions: the one in front of the message (where parsing
    /// stopped) and the one in the prose (where the construct began). The prose
    /// one is what a person can act on.
    static func positionInMessage(_ message: String) -> (line: Int, column: Int)? {
        guard let range = message.range(of: "line ", options: .caseInsensitive) else { return nil }
        let rest = message[range.upperBound...]
        let digits = rest.prefix { $0.isNumber }
        guard let line = Int(digits) else { return nil }
        guard let columnRange = rest.range(of: "column ", options: .caseInsensitive) else {
            return (line, 0)
        }
        let columnDigits = rest[columnRange.upperBound...].prefix { $0.isNumber }
        guard let column = Int(columnDigits) else { return (line, 0) }
        return (line, column)
    }

    /// The first `&anchor` or `*alias` token in the text, if any.
    ///
    /// Scans outside quoted scalars and comments, so a command that legitimately
    /// contains `*` (a glob) or `&` (a shell background operator) is not
    /// mistaken for YAML syntax.
    static func firstAnchorOrAlias(in text: String) -> String? {
        var inSingle = false
        var inDouble = false
        var atLineStart = true
        var previousWasSpace = true
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if inSingle {
                if character == "'" { inSingle = false }
                index = text.index(after: index)
                continue
            }
            if inDouble {
                if character == "\\" {
                    index = text.index(after: index)
                    if index < text.endIndex { index = text.index(after: index) }
                    continue
                }
                if character == "\"" { inDouble = false }
                index = text.index(after: index)
                continue
            }
            switch character {
            case "'": inSingle = true
            case "\"": inDouble = true
            case "#":
                // A comment runs to the end of the line.
                while index < text.endIndex, text[index] != "\n" {
                    index = text.index(after: index)
                }
                continue
            case "&", "*":
                // A token only when it starts a word: `a*b` is not an alias.
                if previousWasSpace || atLineStart {
                    var end = index
                    while end < text.endIndex, !text[end].isWhitespace,
                          !",]}".contains(text[end]) {
                        end = text.index(after: end)
                    }
                    let token = String(text[index..<end])
                    if token.count > 1 { return token }
                }
            case "\n":
                atLineStart = true
                previousWasSpace = true
                index = text.index(after: index)
                continue
            default:
                break
            }
            atLineStart = character == "\n"
            previousWasSpace = character.isWhitespace
            index = text.index(after: index)
        }
        return nil
    }

    /// The key names Yams listed in its duplicate-key message.
    private static func duplicateKeys(in message: String) -> [String] {
        var keys: [String] = []
        for line in message.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard let bracket = text.firstIndex(of: "(") else { continue }
            let key = text[..<bracket].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty, !keys.contains(key) { keys.append(key) }
        }
        return keys
    }

    /// Yams reports `"line:column: error: parser: …"`. The numbers are 1-based and
    /// are the only actionable part of the message, so they are lifted out and
    /// the rest is kept as the reason.
    static func syntaxFailure(_ error: any Error) -> Failure {
        let message = String(describing: error)
        // Yams refuses duplicate keys itself; its message names the keys and
        // their lines, which is exactly what the editor should show.
        if message.contains("expected all keys to be unique") {
            let keys = duplicateKeys(in: message)
            return .shape(reason: keys.isEmpty
                          ? L("同一个键出现了不止一次。")
                          : L("键「\(keys.joined(separator: L("、")))」出现了不止一次。"))
        }
        let firstLine = message.split(separator: "\n").first.map(String.init) ?? message
        var line: Int?
        var column: Int?
        var reason = firstLine
        let parts = firstLine.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        if parts.count >= 3, let parsedLine = Int(parts[0].trimmingCharacters(in: .whitespaces)),
           let parsedColumn = Int(parts[1].trimmingCharacters(in: .whitespaces)) {
            line = parsedLine
            column = parsedColumn
            reason = parts[2].trimmingCharacters(in: .whitespaces)
            if reason.hasPrefix("error:") {
                reason = String(reason.dropFirst("error:".count)).trimmingCharacters(in: .whitespaces)
            }
        }
        // The leading position is where the parser *gave up*; the message usually
        // names the place the problem *started*, and that is the line a person
        // needs. Measured: an unclosed `[` reports `2:6` at the front and
        // "in line 1, column 7" in the text — the bracket is on line 1.
        if let named = positionInMessage(reason) {
            line = named.line
            column = named.column
        }
        return .syntax(line: line, column: column, reason: reason)
    }
}
