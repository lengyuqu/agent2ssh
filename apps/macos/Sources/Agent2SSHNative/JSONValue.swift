import Foundation

/// A JSON tree that keeps everything it was given.
///
/// The playbook editor has one hard requirement that rules out plain `Codable`
/// structs: a field this build does not know about must survive a form edit, a
/// YAML edit and a save. A `Playbook` decoded into fixed properties would drop
/// it silently, and the next save would erase it from `playbooks.toml`. So the
/// wire form is a tree, and the typed model keeps the leftovers beside the
/// fields it understands.
///
/// Integer and floating-point numbers are kept apart on purpose: `2` and `2.0`
/// are different YAML/JSON text, and re-emitting the second as the first would
/// be a silent rewrite of somebody's file.
enum JSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    /// Keys in a stable order, so an unchanged document re-emits byte-identical
    /// text. Foundation's `Dictionary` order is not stable across processes.
    static func sortedKeys(_ object: [String: JSONValue]) -> [String] {
        object.keys.sorted()
    }
}

// MARK: - Reading

extension JSONValue {
    var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    /// A string, or nil. Numbers and booleans are **not** coerced: a playbook
    /// field declared as text that arrives as `123` is somebody else's shape, and
    /// silently stringifying it is how a round trip starts rewriting values.
    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    subscript(key: String) -> JSONValue? {
        objectValue?[key]
    }
}

// MARK: - Writing

extension JSONValue {
    /// A string value that the emitter can quote however it likes.
    static func text(_ value: String?) -> JSONValue {
        value.map { .string($0) } ?? .null
    }

    static func strings(_ values: [String]) -> JSONValue {
        .array(values.map { .string($0) })
    }
}

// MARK: - Codable

extension JSONValue: Codable {
    init(from decoder: any Decoder) throws {
        let single = try decoder.singleValueContainer()
        if single.decodeNil() {
            self = .null
        } else if let value = try? single.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? single.decode(Int.self) {
            self = .int(value)
        } else if let value = try? single.decode(Double.self) {
            self = .double(value)
        } else if let value = try? single.decode(String.self) {
            self = .string(value)
        } else if let value = try? single.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? single.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: single, debugDescription: "Unsupported JSON value.")
        }
    }

    func encode(to encoder: any Encoder) throws {
        var single = encoder.singleValueContainer()
        switch self {
        case .null: try single.encodeNil()
        case .bool(let value): try single.encode(value)
        case .int(let value): try single.encode(value)
        case .double(let value): try single.encode(value)
        case .string(let value): try single.encode(value)
        case .array(let value): try single.encode(value)
        case .object(let value): try single.encode(value)
        }
    }
}

/// A request body that is already a JSON tree.
///
/// `Daemon.mutate` encodes with `.convertToSnakeCase`, which is right for typed
/// models and wrong for this one: the tree's keys came from the daemon and must
/// go back exactly as they arrived. This wrapper is encoded by the daemon with a
/// plain encoder instead (see `Daemon.postJSON`).
struct JSONBody: Encodable, Sendable {
    let value: JSONValue

    func encode(to encoder: any Encoder) throws {
        try value.encode(to: encoder)
    }
}
