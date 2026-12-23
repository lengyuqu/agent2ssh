import Foundation

/// One named command from the daemon's snippet store (`~/.agent2ssh/snippets.json`).
///
/// `name` is the identity: `POST /snippets` replaces the whole entry when the
/// name already exists, and `DELETE /snippets/{name}` removes by name. The
/// daemon trims the name and rejects empty names, control characters, names
/// over 128 characters, an empty command, commands over 64 KiB and
/// descriptions over 4 KiB.
struct Snippet: Codable, Identifiable, Sendable, Equatable {
    let name: String
    let command: String
    let description: String?
    var favorite: Bool? = nil
    var params: [SnippetParameter]? = nil

    var id: String { name }
}

/// What a snippet would put on the wire, worked out before anything is sent.
///
/// The one rule that matters: a snippet must never submit itself. A trailing
/// newline in the stored text is dropped, because pasting it would run the
/// command the moment it was inserted. Line breaks *inside* the text are kept —
/// they are part of what the user wrote — but they are surfaced as a preview
/// requirement, since a shell treats each of them as a submit.
struct SnippetInsertion: Equatable, Sendable {
    /// The text to deliver to the terminal.
    let text: String
    /// The stored command contained line breaks after the trailing one was
    /// dropped. Inserting it will send submit sequences, so the UI must show a
    /// preview and get an explicit confirmation first.
    let needsPreview: Bool
    /// How many line breaks the delivered text carries.
    let lineBreaks: Int

    var isSingleLine: Bool { lineBreaks == 0 }

    /// A one-line rendering for menus and lists: newlines shown as `⏎` so a
    /// multi-line command cannot be mistaken for a single line in a narrow menu.
    static func summary(_ command: String, limit: Int = 60) -> String {
        let flat = command
            .replacingOccurrences(of: "\r\n", with: "⏎")
            .replacingOccurrences(of: "\n", with: "⏎")
            .replacingOccurrences(of: "\r", with: "⏎")
            .trimmingCharacters(in: .whitespaces)
        return flat.count <= limit ? flat : String(flat.prefix(limit)) + "…"
    }

    /// Prepares a stored command for insertion.
    ///
    /// - Trailing line terminators are removed entirely (not just one): a
    ///   snippet saved from a copied shell line often ends with `\n`, and
    ///   keeping it would execute the command on insert.
    /// - A command that is *only* line terminators yields `nil` — there is
    ///   nothing to insert and the caller should refuse rather than send a bare
    ///   submit.
    static func prepare(_ command: String) -> SnippetInsertion? {
        var text = command
        while let last = text.unicodeScalars.last, CharacterSet.newlines.contains(last) {
            text.unicodeScalars.removeLast()
        }
        guard !text.isEmpty else { return nil }
        let breaks = text.unicodeScalars.reduce(into: 0) { count, scalar in
            if CharacterSet.newlines.contains(scalar) { count += 1 }
        }
        return SnippetInsertion(text: text, needsPreview: breaks > 0, lineBreaks: breaks)
    }
}

struct SnippetParameter: Codable, Equatable, Sendable {
    var name: String
    var description: String?
    var `default`: String?
    var required: Bool
}

struct SnippetRequest: Encodable, Sendable {
    let name: String
    let command: String
    let description: String?
    var favorite: Bool?
    var params: [SnippetParameter]?

    init(name: String, command: String, description: String?, favorite: Bool? = nil,
         params: [SnippetParameter]? = nil) {
        self.name = name
        self.command = command
        self.description = description
        self.favorite = favorite
        self.params = params
    }

    /// Mirrors the daemon's own validation so a bad value is caught before the
    /// request is sent. The messages match what the daemon would answer, so the
    /// user sees one wording whichever side rejects it.
    func validate() -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return L("片段名称不能为空。") }
        if trimmed.count > 128 { return L("片段名称最多 128 个字符。") }
        if trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            return L("片段名称不能包含控制字符。")
        }
        if command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return L("片段命令不能为空。")
        }
        if command.utf8.count > 64 * 1024 { return L("片段命令最多 64 KiB。") }
        if let description, description.trimmingCharacters(in: .whitespacesAndNewlines).count > 4_096 {
            return L("片段说明最多 4096 个字符。")
        }
        if let params {
            let names = params.map(\.name)
            if names.contains(where: { $0.isEmpty || $0.trimmingCharacters(in: .whitespacesAndNewlines) != $0 }) {
                return L("参数名称不能为空或包含首尾空白。")
            }
            if Set(names).count != names.count { return L("参数名称不能重复。") }
        }
        return nil
    }
}
