import Foundation

/// The audit confirmation freezes both the route and the exact command shown
/// to the user. Opening this plan only creates an editable terminal draft.
struct QuickTerminalPlan: Identifiable {
    let id = UUID()
    let route: SharedHostRoute
    let command: String
    let instance: UUID
    let revision: UUID?
    let service: String?

    static func prepare(_ command: String) -> SnippetInsertion? {
        // Pasting literal terminal controls can submit an input line or invoke
        // a shell key binding. Keep text and internal line breaks, which the
        // existing Ghostty paste path treats as multi-line input.
        guard command.unicodeScalars.allSatisfy({
            !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\r"
        }) else { return nil }
        return SnippetInsertion.prepare(command)
    }
}
