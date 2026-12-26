import AppKit
import Foundation

// MARK: - Language detection

/// The languages recognized in the read-only preview. Detection is by file name
/// only. Unknown types stay plain text.
enum PreviewLanguage: String, Sendable, CaseIterable {
    case plain
    case json
    case yaml
    case toml
    case ini
    case shell
    case log
    case javascript
    case typescript
    case python
    case rust
    case go
    case c
    case cpp
    case java
    case kotlin
    case swift
    case markdown
    case html
    case css
    case scss
    case less
    case xml
    case sql
    case powershell
    case csharp
    case php
    case ruby
    case lua
    case perl
    case r
    case scala
    case dart
    case graphql
    case protobuf
    case dockerfile
    case makefile
    case cmake
    case conf

    var displayName: String {
        switch self {
        case .plain: L("纯文本")
        case .json: "JSON"
        case .yaml: "YAML"
        case .toml: "TOML"
        case .ini: "INI"
        case .shell: "Shell"
        case .log: L("日志")
        case .javascript: "JavaScript"
        case .typescript: "TypeScript"
        case .python: "Python"
        case .rust: "Rust"
        case .go: "Go"
        case .c: "C"
        case .cpp: "C++"
        case .java: "Java"
        case .kotlin: "Kotlin"
        case .swift: "Swift"
        case .markdown: "Markdown"
        case .html: "HTML"
        case .css: "CSS"
        case .scss: "SCSS"
        case .less: "Less"
        case .xml: "XML"
        case .sql: "SQL"
        case .powershell: "PowerShell"
        case .csharp: "C#"
        case .php: "PHP"
        case .ruby: "Ruby"
        case .lua: "Lua"
        case .perl: "Perl"
        case .r: "R"
        case .scala: "Scala"
        case .dart: "Dart"
        case .graphql: "GraphQL"
        case .protobuf: "Protobuf"
        case .dockerfile: "Dockerfile"
        case .makefile: "Makefile"
        case .cmake: "CMake"
        case .conf: "CONF"
        }
    }

    private static let extensionLanguage: [String: PreviewLanguage] = [
        "json": .json,
        "yaml": .yaml, "yml": .yaml,
        "toml": .toml,
        "ini": .ini, "cfg": .ini, "properties": .ini,
        "sh": .shell, "bash": .shell, "zsh": .shell, "ksh": .shell,
        "log": .log,
        "js": .javascript, "jsx": .javascript, "mjs": .javascript, "cjs": .javascript,
        "ts": .typescript, "tsx": .typescript, "mts": .typescript, "cts": .typescript,
        "py": .python, "pyi": .python,
        "rs": .rust,
        "go": .go,
        "c": .c, "h": .c,
        "cc": .cpp, "cpp": .cpp, "cxx": .cpp, "hpp": .cpp, "hh": .cpp, "hxx": .cpp,
        "java": .java,
        "kt": .kotlin, "kts": .kotlin,
        "swift": .swift,
        "md": .markdown, "markdown": .markdown,
        "html": .html, "htm": .html,
        "css": .css, "scss": .scss, "less": .less,
        "xml": .xml, "xsd": .xml, "xsl": .xml, "xslt": .xml, "svg": .xml,
        "sql": .sql,
        "ps1": .powershell, "psm1": .powershell, "psd1": .powershell,
        "cs": .csharp, "php": .php, "rb": .ruby, "lua": .lua,
        "pl": .perl, "pm": .perl, "r": .r, "scala": .scala, "sc": .scala, "dart": .dart,
        "graphql": .graphql, "gql": .graphql, "proto": .protobuf,
        "dockerfile": .dockerfile, "mk": .makefile, "cmake": .cmake, "conf": .conf
    ]

    private static let fileNameLanguage: [String: PreviewLanguage] = [
        ".bashrc": .shell, ".bash_profile": .shell, ".bash_login": .shell, ".bash_logout": .shell,
        ".profile": .shell, ".zshrc": .shell, ".zprofile": .shell, ".zshenv": .shell,
        ".zlogin": .shell, ".zlogout": .shell, ".kshrc": .shell,
        "syslog": .log, "messages": .log,
        ".editorconfig": .ini, ".gitconfig": .ini,
        "dockerfile": .dockerfile, "makefile": .makefile, "gnumakefile": .makefile,
        "cmakelists.txt": .cmake
    ]

    static func detect(fileName: String) -> PreviewLanguage {
        let lower = fileName.lowercased()
        if let fixed = fileNameLanguage[lower] { return fixed }
        if lower.hasPrefix("dockerfile.") { return .dockerfile }
        if let dot = lower.lastIndex(of: ".") {
            let ext = String(lower[lower.index(after: dot)...])
            if let language = extensionLanguage[ext] { return language }
            // Rotated logs: `service.log.1`, `service.log.2026-12-25`.
            if ext.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "-") }),
               lower[..<dot].hasSuffix(".log") {
                return .log
            }
        }
        return .plain
    }
}

/// Token categories the display palette colors. Newlines and unrecognized
/// text are never spanned: they stay `.plain`.
enum PreviewTokenKind: String, Sendable, CaseIterable {
    case plain
    case comment
    case keyword
    case string
    case number
    case literal
    case key
    case punctuation
    case variable
    case attribute
    case timestamp
    case logTrace
    case logDebug
    case logInfo
    case logNotice
    case logWarn
    case logError
    case logFatal
}

/// A UTF-16 range (the unit `NSAttributedString` uses) and its token kind.
/// Spans are strictly ordered and never overlap; the characters themselves are
/// never changed, inserted or removed.
struct PreviewHighlightSpan: Equatable, Sendable {
    let location: Int
    let length: Int
    let kind: PreviewTokenKind
}

struct PreviewHighlightResult: Equatable, Sendable {
    let language: PreviewLanguage
    let spans: [PreviewHighlightSpan]
}

/// Lets a tokenizer stop between chunks when its owning request is cancelled.
struct PreviewHighlightCancellation: Sendable {
    let isCancelled: @Sendable () -> Bool

    static let none = PreviewHighlightCancellation(isCancelled: { false })
    static var current: PreviewHighlightCancellation {
        PreviewHighlightCancellation(isCancelled: { Task.isCancelled })
    }
}

// MARK: - Palette

struct PreviewRGB: Equatable, Sendable {
    let r: UInt8
    let g: UInt8
    let b: UInt8

    init(_ r: UInt8, _ g: UInt8, _ b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }

    /// WCAG relative luminance.
    var luminance: Double {
        func channel(_ value: UInt8) -> Double {
            let s = Double(value) / 255
            return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b)
    }

    func contrast(with other: PreviewRGB) -> Double {
        let a = luminance
        let b = other.luminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
}

struct PreviewPalette: Equatable, Sendable {
    enum Appearance: String, Sendable {
        case light, dark, highContrastLight, highContrastDark
    }

    let appearance: Appearance
    let background: PreviewRGB
    let plain: PreviewRGB
    let comment: PreviewRGB
    let keyword: PreviewRGB
    let string: PreviewRGB
    let number: PreviewRGB
    let literal: PreviewRGB
    let key: PreviewRGB
    let punctuation: PreviewRGB
    let variable: PreviewRGB
    let attribute: PreviewRGB
    let timestamp: PreviewRGB
    let logTrace: PreviewRGB
    let logDebug: PreviewRGB
    let logInfo: PreviewRGB
    let logNotice: PreviewRGB
    let logWarn: PreviewRGB
    let logError: PreviewRGB
    let logFatal: PreviewRGB

    var isHighContrast: Bool {
        appearance == .highContrastLight || appearance == .highContrastDark
    }

    func rgb(for kind: PreviewTokenKind) -> PreviewRGB {
        switch kind {
        case .plain: plain
        case .comment: comment
        case .keyword: keyword
        case .string: string
        case .number: number
        case .literal: literal
        case .key: key
        case .punctuation: punctuation
        case .variable: variable
        case .attribute: attribute
        case .timestamp: timestamp
        case .logTrace: logTrace
        case .logDebug: logDebug
        case .logInfo: logInfo
        case .logNotice: logNotice
        case .logWarn: logWarn
        case .logError: logError
        case .logFatal: logFatal
        }
    }

    static func resolve(dark: Bool, highContrast: Bool) -> PreviewPalette {
        if highContrast {
            return dark ? .highContrastDark : .highContrastLight
        }
        return dark ? .dark : .light
    }

    /// Resolves from the view's actual AppKit appearance and the system's
    /// Increase Contrast setting, so an app theme switch and the accessibility
    /// setting both take effect without restarting the preview.
    @MainActor
    static func current(for appearance: NSAppearance?) -> PreviewPalette {
        let effective = appearance ?? NSApp?.effectiveAppearance ?? NSAppearance(named: .aqua)
        let matched = effective?.bestMatch(from: [
            .accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua,
            .darkAqua, .aqua
        ])
        let dark = matched == .accessibilityHighContrastDarkAqua || matched == .darkAqua
        let highByAppearance = matched == .accessibilityHighContrastDarkAqua
            || matched == .accessibilityHighContrastAqua
        let high = highByAppearance || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        return resolve(dark: dark, highContrast: high)
    }

    static let light = PreviewPalette(
        appearance: .light,
        background: PreviewRGB(255, 255, 255),
        plain: PreviewRGB(31, 35, 40),
        comment: PreviewRGB(94, 104, 114),
        keyword: PreviewRGB(124, 31, 162),
        string: PreviewRGB(0, 110, 60),
        number: PreviewRGB(0, 70, 150),
        literal: PreviewRGB(150, 55, 0),
        key: PreviewRGB(140, 0, 80),
        punctuation: PreviewRGB(70, 80, 90),
        variable: PreviewRGB(0, 90, 120),
        attribute: PreviewRGB(130, 70, 0),
        timestamp: PreviewRGB(70, 80, 90),
        logTrace: PreviewRGB(94, 104, 114),
        logDebug: PreviewRGB(0, 70, 150),
        logInfo: PreviewRGB(0, 90, 120),
        logNotice: PreviewRGB(70, 100, 40),
        logWarn: PreviewRGB(130, 80, 0),
        logError: PreviewRGB(170, 20, 30),
        logFatal: PreviewRGB(120, 0, 0))

    static let dark = PreviewPalette(
        appearance: .dark,
        background: PreviewRGB(24, 26, 31),
        plain: PreviewRGB(230, 235, 242),
        comment: PreviewRGB(150, 160, 172),
        keyword: PreviewRGB(255, 140, 105),
        string: PreviewRGB(160, 220, 255),
        number: PreviewRGB(130, 190, 255),
        literal: PreviewRGB(255, 180, 90),
        key: PreviewRGB(255, 160, 190),
        punctuation: PreviewRGB(200, 208, 218),
        variable: PreviewRGB(130, 225, 205),
        attribute: PreviewRGB(235, 200, 120),
        timestamp: PreviewRGB(160, 170, 180),
        logTrace: PreviewRGB(150, 160, 172),
        logDebug: PreviewRGB(130, 190, 255),
        logInfo: PreviewRGB(120, 220, 230),
        logNotice: PreviewRGB(160, 220, 160),
        logWarn: PreviewRGB(255, 205, 100),
        logError: PreviewRGB(255, 130, 130),
        logFatal: PreviewRGB(255, 125, 145))

    static let highContrastLight = PreviewPalette(
        appearance: .highContrastLight,
        background: PreviewRGB(255, 255, 255),
        plain: PreviewRGB(0, 0, 0),
        comment: PreviewRGB(43, 47, 51),
        keyword: PreviewRGB(74, 0, 132),
        string: PreviewRGB(0, 74, 34),
        number: PreviewRGB(0, 38, 110),
        literal: PreviewRGB(105, 44, 0),
        key: PreviewRGB(110, 0, 60),
        punctuation: PreviewRGB(28, 32, 36),
        variable: PreviewRGB(0, 62, 88),
        attribute: PreviewRGB(96, 42, 0),
        timestamp: PreviewRGB(40, 44, 48),
        logTrace: PreviewRGB(62, 66, 70),
        logDebug: PreviewRGB(0, 38, 110),
        logInfo: PreviewRGB(0, 62, 88),
        logNotice: PreviewRGB(62, 50, 0),
        logWarn: PreviewRGB(89, 58, 0),
        logError: PreviewRGB(140, 0, 15),
        logFatal: PreviewRGB(95, 0, 0))

    static let highContrastDark = PreviewPalette(
        appearance: .highContrastDark,
        background: PreviewRGB(0, 0, 0),
        plain: PreviewRGB(255, 255, 255),
        comment: PreviewRGB(204, 210, 218),
        keyword: PreviewRGB(255, 170, 140),
        string: PreviewRGB(160, 230, 255),
        number: PreviewRGB(140, 200, 255),
        literal: PreviewRGB(255, 200, 110),
        key: PreviewRGB(255, 180, 205),
        punctuation: PreviewRGB(220, 228, 236),
        variable: PreviewRGB(140, 235, 215),
        attribute: PreviewRGB(245, 215, 150),
        timestamp: PreviewRGB(210, 216, 224),
        logTrace: PreviewRGB(195, 201, 209),
        logDebug: PreviewRGB(140, 200, 255),
        logInfo: PreviewRGB(130, 235, 245),
        logNotice: PreviewRGB(170, 235, 170),
        logWarn: PreviewRGB(255, 215, 110),
        logError: PreviewRGB(255, 145, 145),
        logFatal: PreviewRGB(255, 110, 130))
}

// MARK: - Style & renderer

/// AppKit objects used to build the display-only attributed string. Created on
/// the main actor and then only read from the highlight task.
struct PreviewHighlightStyle: @unchecked Sendable {
    let palette: PreviewPalette
    let font: NSFont
    let plainColor: NSColor
    let background: NSColor
    private let colors: [PreviewTokenKind: NSColor]

    @MainActor
    init(palette: PreviewPalette, fontSize: CGFloat = 11.5) {
        self.palette = palette
        font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        func nsColor(_ rgb: PreviewRGB) -> NSColor {
            NSColor(srgbRed: CGFloat(rgb.r) / 255, green: CGFloat(rgb.g) / 255,
                    blue: CGFloat(rgb.b) / 255, alpha: 1)
        }
        plainColor = nsColor(palette.plain)
        background = nsColor(palette.background)
        var map: [PreviewTokenKind: NSColor] = [:]
        for kind in PreviewTokenKind.allCases {
            map[kind] = nsColor(palette.rgb(for: kind))
        }
        colors = map
    }

    func color(for kind: PreviewTokenKind) -> NSColor {
        colors[kind] ?? plainColor
    }

    func plainAttributedString(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: plainColor])
    }
}

enum PreviewHighlightRenderer {
    /// Applies foreground colors only. The attributed string's characters are
    /// exactly `text` — no prefixes, no line numbers, no rewritten newlines.
    static func makeAttributedString(text: String, spans: [PreviewHighlightSpan],
                                     style: PreviewHighlightStyle) -> NSAttributedString {
        let result = NSMutableAttributedString(
            string: text, attributes: [.font: style.font, .foregroundColor: style.plainColor])
        let length = result.length
        for span in spans where span.kind != .plain && span.length > 0 {
            guard span.location >= 0, span.location <= length,
                  span.length <= length - span.location else { continue }
            result.addAttribute(.foregroundColor, value: style.color(for: span.kind),
                                range: NSRange(location: span.location, length: span.length))
        }
        return result
    }

    static func plain(text: String, style: PreviewHighlightStyle) -> NSAttributedString {
        style.plainAttributedString(text)
    }
}

// MARK: - Highlight model

/// Runs tokenization and attributed-string construction away from the main
/// actor. One request identity owns the result: starting another request,
/// switching documents, or closing the preview cancels the task and any late
/// result is discarded.
@MainActor
final class PreviewHighlightModel {
    typealias Operation = @Sendable (String, PreviewLanguage, PreviewHighlightStyle,
                                     PreviewHighlightCancellation) async throws -> NSAttributedString

    private(set) var generation = UUID()
    private(set) var requestID: UUID?
    private(set) var language: PreviewLanguage = .plain
    private(set) var palette: PreviewPalette = .light
    private(set) var highlighted: NSAttributedString?
    private(set) var isHighlighting = false
    var onUpdate: (() -> Void)?

    private var task: Task<Void, Never>?

    nonisolated static let defaultOperation: Operation = { text, language, style, cancellation in
        let spans = try PreviewSyntax.tokenize(text: text, language: language,
                                               cancellation: cancellation).spans
        return PreviewHighlightRenderer.makeAttributedString(text: text, spans: spans, style: style)
    }

    func highlight(text: String, fileName: String, requestID: UUID, palette: PreviewPalette,
                   style: PreviewHighlightStyle,
                   operation: @escaping Operation = PreviewHighlightModel.defaultOperation) {
        task?.cancel()
        task = nil
        let generation = UUID()
        let language = PreviewLanguage.detect(fileName: fileName)
        self.generation = generation
        self.requestID = requestID
        self.language = language
        self.palette = palette
        self.highlighted = nil
        guard language != .plain else {
            isHighlighting = false
            return
        }
        isHighlighting = true
        task = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let value = try await operation(text, language, style, .current)
                await MainActor.run {
                    guard let self, !Task.isCancelled, self.generation == generation,
                          self.requestID == requestID else { return }
                    self.highlighted = value
                    self.isHighlighting = false
                    self.task = nil
                    self.onUpdate?()
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.generation == generation,
                          self.requestID == requestID else { return }
                    self.isHighlighting = false
                    self.task = nil
                    self.onUpdate?()
                }
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        generation = UUID()
        requestID = nil
        highlighted = nil
        isHighlighting = false
    }
}

// MARK: - Tokenizer

enum PreviewSyntax {
    static func tokenize(text: String, language: PreviewLanguage,
                         cancellation: PreviewHighlightCancellation = .none) throws -> PreviewHighlightResult {
        guard language != .plain, !text.isEmpty else {
            return PreviewHighlightResult(language: language, spans: [])
        }
        if cancellation.isCancelled() { throw CancellationError() }
        if let grammar = PreviewSyntaxRules.grammars[language] {
            return PreviewHighlightResult(language: language,
                                          spans: try grammar.scan(text, cancellation: cancellation))
        }
        let runes = RuneText(text)
        var sink = SpanSink()
        switch language {
        case .plain: break
        case .json: try lexJSON(runes, &sink, cancellation)
        case .yaml: try lexYAML(runes, &sink, cancellation)
        case .toml: try lexTOML(runes, &sink, cancellation)
        case .ini: try lexINI(runes, &sink, cancellation)
        case .shell: try lexShell(runes, &sink, cancellation)
        case .log: try lexLog(runes, &sink, cancellation)
        case .javascript: try lexCLike(runes, &sink, cancellation, .javascript)
        case .typescript: try lexCLike(runes, &sink, cancellation, .typescript)
        case .c: try lexCLike(runes, &sink, cancellation, .c)
        case .cpp: try lexCLike(runes, &sink, cancellation, .cpp)
        case .java: try lexCLike(runes, &sink, cancellation, .java)
        case .kotlin: try lexCLike(runes, &sink, cancellation, .kotlin)
        case .swift: try lexCLike(runes, &sink, cancellation, .swift)
        case .rust: try lexCLike(runes, &sink, cancellation, .rust)
        case .go: try lexCLike(runes, &sink, cancellation, .go)
        case .python: try lexPython(runes, &sink, cancellation)
        case .markdown, .html, .xml, .css, .scss, .less, .sql, .powershell, .csharp,
             .php, .ruby, .lua, .perl, .r, .scala, .dart, .graphql, .protobuf,
             .dockerfile, .makefile, .cmake, .conf:
            break // The rule-based grammars return above.
        }
        return PreviewHighlightResult(language: language, spans: sink.spans)
    }
}

// MARK: - Scanner primitives

private struct RuneText {
    let scalars: [Unicode.Scalar]
    let offsets: [Int]

    init(_ text: String) {
        var scalars: [Unicode.Scalar] = []
        var offsets: [Int] = []
        scalars.reserveCapacity(text.unicodeScalars.count)
        offsets.reserveCapacity(text.unicodeScalars.count + 1)
        offsets.append(0)
        var offset = 0
        for scalar in text.unicodeScalars {
            scalars.append(scalar)
            offset += scalar.value > 0xFFFF ? 2 : 1
            offsets.append(offset)
        }
        self.scalars = scalars
        self.offsets = offsets
    }

    var count: Int { scalars.count }
    @inline(__always) func v(_ index: Int) -> UInt32 { scalars[index].value }
    @inline(__always) func utf16(_ index: Int) -> Int { offsets[index] }
    @inline(__always) func isOne(_ index: Int, _ ascii: UInt32) -> Bool {
        index >= 0 && index < count && scalars[index].value == ascii
    }
}

private struct SpanSink {
    private(set) var spans: [PreviewHighlightSpan] = []

    mutating func add(_ start: Int, _ end: Int, _ kind: PreviewTokenKind, _ text: RuneText) {
        guard kind != .plain, end > start else { return }
        let location = text.utf16(start)
        let length = text.utf16(end) - location
        guard length > 0 else { return }
        if var last = spans.last, last.kind == kind, last.location + last.length == location {
            last = PreviewHighlightSpan(location: last.location, length: last.length + length, kind: kind)
            spans[spans.count - 1] = last
        } else {
            spans.append(PreviewHighlightSpan(location: location, length: length, kind: kind))
        }
    }
}

private struct LineCursor {
    let text: RuneText
    private var index = 0

    init(_ text: RuneText) { self.text = text }

    mutating func next() -> (start: Int, end: Int)? {
        guard index < text.count else { return nil }
        let start = index
        while index < text.count {
            let v = text.v(index)
            if v == 10 || v == 13 {
                let end = index
                if v == 13 && index + 1 < text.count && text.v(index + 1) == 10 {
                    index += 2
                } else {
                    index += 1
                }
                return (start, end)
            }
            index += 1
        }
        return (start, text.count)
    }
}

@inline(__always) private func isASCIISpace(_ v: UInt32) -> Bool { v == 32 || v == 9 }
@inline(__always) private func isLineBreak(_ v: UInt32) -> Bool { v == 10 || v == 13 }
@inline(__always) private func isDigit(_ v: UInt32) -> Bool { v >= 48 && v <= 57 }
@inline(__always) private func isHex(_ v: UInt32) -> Bool {
    isDigit(v) || (v >= 65 && v <= 70) || (v >= 97 && v <= 102)
}
@inline(__always) private func isASCIIAlpha(_ v: UInt32) -> Bool {
    (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
}
@inline(__always) private func isWordStart(_ v: UInt32) -> Bool {
    isASCIIAlpha(v) || v == 95 || v >= 128
}
@inline(__always) private func isWordContinue(_ v: UInt32) -> Bool {
    isASCIIAlpha(v) || isDigit(v) || v == 95 || v >= 128
}
@inline(__always) private func checkCancellation(_ counter: Int, _ cancellation: PreviewHighlightCancellation) throws {
    if counter & 0xFF == 0 && cancellation.isCancelled() { throw CancellationError() }
}

@inline(__always) private func scalarsEqual(_ text: RuneText, _ start: Int, _ ascii: [UInt8]) -> Bool {
    guard start >= 0, start + ascii.count <= text.count else { return false }
    for offset in 0..<ascii.count where text.v(start + offset) != UInt32(ascii[offset]) {
        return false
    }
    return true
}

// MARK: JSON

private func lexJSON(_ text: RuneText, _ sink: inout SpanSink,
                     _ cancellation: PreviewHighlightCancellation) throws {
    var i = 0
    let n = text.count
    var steps = 0
    while i < n {
        try checkCancellation(steps, cancellation)
        steps += 1
        let v = text.v(i)
        if v == 32 || v == 9 || isLineBreak(v) { i += 1; continue }
        if v == 34 { // "
            let start = i
            i += 1
            while i < n {
                let c = text.v(i)
                if c == 92 { i += 2; continue } // backslash escape
                if c == 34 { i += 1; break }
                if isLineBreak(c) { break } // malformed JSON string stops at line
                i += 1
            }
            let end = min(i, n)
            var look = end
            while look < n && (isASCIISpace(text.v(look)) || isLineBreak(text.v(look))) { look += 1 }
            let isKey = look < n && text.v(look) == 58 // :
            sink.add(start, end, isKey ? .key : .string, text)
            continue
        }
        if isDigit(v) || (v == 45 && i + 1 < n && isDigit(text.v(i + 1))) {
            let start = i
            if v == 45 { i += 1 }
            while i < n && isDigit(text.v(i)) { i += 1 }
            if i < n && text.v(i) == 46 { // .
                i += 1
                while i < n && isDigit(text.v(i)) { i += 1 }
            }
            if i < n && (text.v(i) == 101 || text.v(i) == 69) { // e E
                let mark = i
                i += 1
                if i < n && (text.v(i) == 43 || text.v(i) == 45) { i += 1 }
                if i < n && isDigit(text.v(i)) {
                    while i < n && isDigit(text.v(i)) { i += 1 }
                } else {
                    i = mark
                }
            }
            sink.add(start, i, .number, text)
            continue
        }
        if isASCIIAlpha(v) {
            let start = i
            while i < n && isWordContinue(text.v(i)) { i += 1 }
            let word = String(String.UnicodeScalarView(text.scalars[start..<i]))
            if word == "true" || word == "false" || word == "null" {
                sink.add(start, i, .literal, text)
            }
            continue
        }
        if v == 123 || v == 125 || v == 91 || v == 93 || v == 44 || v == 58 {
            sink.add(i, i + 1, .punctuation, text)
        }
        i += 1
    }
}

// MARK: YAML

private func lexYAML(_ text: RuneText, _ sink: inout SpanSink,
                     _ cancellation: PreviewHighlightCancellation) throws {
    var cursor = LineCursor(text)
    var blockIndent: Int?
    var steps = 0
    while let line = cursor.next() {
        try checkCancellation(steps, cancellation)
        steps += 1
        var p = line.start
        while p < line.end && isASCIISpace(text.v(p)) { p += 1 }
        if p == line.end {
            continue
        }
        let indent = p - line.start
        if let active = blockIndent {
            if indent > active {
                sink.add(p, line.end, .string, text)
                continue
            }
            blockIndent = nil
        }
        if text.v(p) == 35 {
            sink.add(p, line.end, .comment, text)
            continue
        }
        // Document markers.
        let rest = line.end - p
        if rest == 3 && (scalarsEqual(text, p, [45, 45, 45]) || scalarsEqual(text, p, [46, 46, 46])) {
            sink.add(p, line.end, .keyword, text)
            continue
        }
        // List markers.
        var listGuard = 0
        while p < line.end && text.v(p) == 45 &&
                (p + 1 == line.end || isASCIISpace(text.v(p + 1))) {
            sink.add(p, p + 1, .punctuation, text)
            p += 1
            while p < line.end && isASCIISpace(text.v(p)) { p += 1 }
            listGuard += 1
            if listGuard > 16 { break }
        }
        if p >= line.end { continue }
        if text.v(p) == 35 {
            sink.add(p, line.end, .comment, text)
            continue
        }
        // Leading anchor / alias / tag before a key.
        while p < line.end, text.v(p) == 38 || text.v(p) == 42 || text.v(p) == 33 {
            let start = p
            p += 1
            while p < line.end && !isASCIISpace(text.v(p)) && text.v(p) != 35 { p += 1 }
            sink.add(start, p, .attribute, text)
            while p < line.end && isASCIISpace(text.v(p)) { p += 1 }
        }
        if p >= line.end { continue }
        if text.v(p) == 35 {
            sink.add(p, line.end, .comment, text)
            continue
        }
        // Find a mapping colon followed by whitespace or end of line.
        var colon: Int?
        var q: Int = p
        while q < line.end {
            let c = text.v(q)
            if c == 34 || c == 39 {
                let quote = c
                q += 1
                while q < line.end {
                    let d = text.v(q)
                    if quote == 34 && d == 92 { q += 2; continue }
                    if d == quote {
                        if quote == 39 && q + 1 < line.end && text.v(q + 1) == 39 { q += 2; continue }
                        q += 1
                        break
                    }
                    q += 1
                }
                continue
            }
            if c == 35 && (q == p || isASCIISpace(text.v(q - 1))) { break }
            if c == 58 && (q + 1 == line.end || isASCIISpace(text.v(q + 1))) {
                colon = q
                break
            }
            q += 1
        }
        if let colon, colon > p {
            var keyEnd = colon
            while keyEnd > p && isASCIISpace(text.v(keyEnd - 1)) { keyEnd -= 1 }
            if keyEnd > p && text.v(p) != 91 && text.v(p) != 123 {
                sink.add(p, keyEnd, .key, text)
                sink.add(colon, colon + 1, .punctuation, text)
                p = colon + 1
            }
        }
        let block = try lexYAMLValue(text, from: p, to: line.end, baseIndent: indent,
                                     sink: &sink, cancellation: cancellation)
        if block { blockIndent = indent }
    }
}

/// Returns true when a block scalar (`|` / `>`) was opened on this line.
private func lexYAMLValue(_ text: RuneText, from: Int, to: Int, baseIndent: Int,
                          sink: inout SpanSink,
                          cancellation: PreviewHighlightCancellation) throws -> Bool {
    var i = from
    var atScalarStart = true
    var steps = 0
    while i < to {
        try checkCancellation(steps, cancellation)
        steps += 1
        let v = text.v(i)
        if isASCIISpace(v) { i += 1; continue }
        if v == 35 && (i == from || isASCIISpace(text.v(i - 1))) {
            sink.add(i, to, .comment, text)
            return false
        }
        if atScalarStart && (v == 124 || v == 62) { // | or >
            var j = i + 1
            while j < to && (text.v(j) == 43 || text.v(j) == 45 || isDigit(text.v(j))) { j += 1 }
            if j == to || isASCIISpace(text.v(j)) || text.v(j) == 35 {
                sink.add(i, j, .keyword, text)
                var k = j
                while k < to && isASCIISpace(text.v(k)) { k += 1 }
                if k < to && text.v(k) == 35 { sink.add(k, to, .comment, text) }
                return true
            }
        }
        atScalarStart = false
        if v == 38 || v == 42 || v == 33 {
            let start = i
            i += 1
            while i < to && !isASCIISpace(text.v(i)) && text.v(i) != 44 && text.v(i) != 93 && text.v(i) != 125 { i += 1 }
            sink.add(start, i, .attribute, text)
            continue
        }
        if v == 34 || v == 39 {
            let start = i
            let quote = v
            i += 1
            while i < to {
                let c = text.v(i)
                if quote == 34 && c == 92 { i += 2; continue }
                if c == quote {
                    if quote == 39 && i + 1 < to && text.v(i + 1) == 39 { i += 2; continue }
                    i += 1
                    break
                }
                i += 1
            }
            let end = min(i, to)
            sink.add(start, end, .string, text)
            if quote == 34 && end > start + 1 && text.v(start) == 34 { i = end }
            continue
        }
        if v == 91 || v == 93 || v == 123 || v == 125 || v == 44 {
            sink.add(i, i + 1, .punctuation, text)
            i += 1
            continue
        }
        if isDigit(v) || (v == 45 && i + 1 < to && isDigit(text.v(i + 1))) ||
            (v == 43 && i + 1 < to && isDigit(text.v(i + 1))) {
            let start = i
            if v == 45 || v == 43 { i += 1 }
            while i < to {
                let c = text.v(i)
                if isDigit(c) || isASCIIAlpha(c) || c == 46 || c == 58 || c == 95 || c == 43 || c == 45 {
                    i += 1
                } else { break }
            }
            sink.add(start, i, .number, text)
            continue
        }
        if v == 126 { // ~
            sink.add(i, i + 1, .literal, text)
            i += 1
            continue
        }
        if isASCIIAlpha(v) {
            let start = i
            while i < to {
                let c = text.v(i)
                if isASCIIAlpha(c) || isDigit(c) || c == 95 || c == 45 { i += 1 } else { break }
            }
            let word = String(String.UnicodeScalarView(text.scalars[start..<i])).lowercased()
            if ["true", "false", "null", "yes", "no", "on", "off"].contains(word) {
                sink.add(start, i, .literal, text)
            } else {
                sink.add(start, i, .string, text)
            }
            continue
        }
        if v >= 128 {
            let start = i
            while i < to {
                let c = text.v(i)
                if isASCIISpace(c) || c == 35 || c == 44 || c == 91 || c == 93 || c == 123 || c == 125 { break }
                i += 1
            }
            if i == start { i += 1 } else { sink.add(start, i, .string, text) }
            continue
        }
        i += 1
    }
    return false
}

// MARK: TOML

private func findTripleQuote(_ text: RuneText, from: Int, to: Int, quote: UInt32) -> Int? {
    guard from + 2 < to else { return nil }
    var i = from
    while i + 2 < to {
        if text.v(i) == quote && text.v(i + 1) == quote && text.v(i + 2) == quote {
            // A run of 4 or 5 quotes ends the string at the last three; taking
            // the first triple is still a valid close and the rest is parsed
            // as trailing text.
            return i
        }
        i += 1
    }
    return nil
}

private func lexTOML(_ text: RuneText, _ sink: inout SpanSink,
                     _ cancellation: PreviewHighlightCancellation) throws {
    var cursor = LineCursor(text)
    var pending: (start: Int, quote: UInt32)?
    var bracketDepth = 0
    var steps = 0
    while let line = cursor.next() {
        try checkCancellation(steps, cancellation)
        steps += 1
        var i = line.start
        if let open = pending {
            if let close = findTripleQuote(text, from: line.start, to: line.end, quote: open.quote) {
                sink.add(open.start, close + 3, .string, text)
                pending = nil
                i = close + 3
            } else {
                continue
            }
        }
        while i < line.end && isASCIISpace(text.v(i)) { i += 1 }
        if i >= line.end { continue }
        if text.v(i) == 35 {
            sink.add(i, line.end, .comment, text)
            continue
        }
        if bracketDepth > 0 {
            // Continuation of a multi-line array/inline table. Values are
            // scanned without the leading `key =` rule.
            while i < line.end {
                let v = text.v(i)
                if isASCIISpace(v) { i += 1; continue }
                if v == 35 {
                    sink.add(i, line.end, .comment, text)
                    break
                }
                if v == 34 || v == 39 {
                    let start = i
                    if i + 2 < line.end && text.v(i + 1) == v && text.v(i + 2) == v {
                        if let close = findTripleQuote(text, from: i + 3, to: line.end, quote: v) {
                            sink.add(start, close + 3, .string, text)
                            i = close + 3
                        } else {
                            pending = (start, v)
                            i = line.end
                        }
                        continue
                    }
                    i += 1
                    while i < line.end {
                        let c = text.v(i)
                        if v == 34 && c == 92 { i += 2; continue }
                        if c == v { i += 1; break }
                        i += 1
                    }
                    sink.add(start, min(i, line.end), .string, text)
                    continue
                }
                if v == 91 || v == 123 || v == 93 || v == 125 || v == 44 || v == 61 {
                    if v == 91 || v == 123 { bracketDepth += 1 }
                    if v == 93 || v == 125 { bracketDepth = max(0, bracketDepth - 1) }
                    sink.add(i, i + 1, .punctuation, text)
                    i += 1
                    continue
                }
                if isDigit(v) || ((v == 45 || v == 43) && i + 1 < line.end && isDigit(text.v(i + 1))) {
                    let start = i
                    if v == 45 || v == 43 { i += 1 }
                    while i < line.end {
                        let c = text.v(i)
                        if isDigit(c) || isASCIIAlpha(c) || c == 95 || c == 46 || c == 58 || c == 43 || c == 45 { i += 1 } else { break }
                    }
                    sink.add(start, i, .number, text)
                    continue
                }
                if isASCIIAlpha(v) {
                    let start = i
                    while i < line.end && (isASCIIAlpha(text.v(i)) || isDigit(text.v(i)) || text.v(i) == 95) { i += 1 }
                    let word = String(String.UnicodeScalarView(text.scalars[start..<i]))
                    if ["true", "false", "inf", "nan"].contains(word) {
                        sink.add(start, i, .literal, text)
                    } else {
                        var look = i
                        while look < line.end && isASCIISpace(text.v(look)) { look += 1 }
                        if look < line.end, text.v(look) == 61 { sink.add(start, i, .key, text) }
                    }
                    continue
                }
                i += 1
            }
            if pending == nil, bracketDepth == 0 { bracketDepth = 0 }
            continue
        }
        if text.v(i) == 91 { // table header [a.b] or [[a.b]]
            let start = i
            let double = i + 1 < line.end && text.v(i + 1) == 91
            i += double ? 2 : 1
            let nameStart = i
            while i < line.end && text.v(i) != 93 { i += 1 }
            let nameEnd = i
            sink.add(start, nameStart, .punctuation, text)
            if nameEnd > nameStart { sink.add(nameStart, nameEnd, .key, text) }
            if i < line.end {
                if double && i + 1 < line.end && text.v(i + 1) == 93 {
                    sink.add(i, i + 2, .punctuation, text)
                    i += 2
                } else {
                    sink.add(i, i + 1, .punctuation, text)
                    i += 1
                }
            }
            while i < line.end && isASCIISpace(text.v(i)) { i += 1 }
            if i < line.end, text.v(i) == 35 { sink.add(i, line.end, .comment, text) }
            continue
        }
        // Split key = value outside quotes.
        var equals: Int?
        var q = i
        while q < line.end {
            let c = text.v(q)
            if c == 34 || c == 39 {
                let quote = c
                q += 1
                while q < line.end {
                    let d = text.v(q)
                    if quote == 34 && d == 92 { q += 2; continue }
                    if d == quote { q += 1; break }
                    q += 1
                }
                continue
            }
            if c == 35 { break }
            if c == 61 { equals = q; break }
            q += 1
        }
        guard let equals, equals > i else {
            // Not a key/value line: scan for comments only.
            var k = i
            while k < line.end {
                if text.v(k) == 35 { sink.add(k, line.end, .comment, text); break }
                k += 1
            }
            continue
        }
        var keyEnd = equals
        while keyEnd > i && isASCIISpace(text.v(keyEnd - 1)) { keyEnd -= 1 }
        if keyEnd > i { sink.add(i, keyEnd, .key, text) }
        sink.add(equals, equals + 1, .punctuation, text)
        i = equals + 1
        bracketDepth = 0
        var expectKey = false
        while i < line.end {
            try checkCancellation(steps, cancellation)
            steps += 1
            let v = text.v(i)
            if isASCIISpace(v) { i += 1; continue }
            if v == 35 {
                sink.add(i, line.end, .comment, text)
                break
            }
            if v == 34 || v == 39 {
                let start = i
                if i + 2 < line.end && text.v(i + 1) == v && text.v(i + 2) == v {
                    if let close = findTripleQuote(text, from: i + 3, to: line.end, quote: v) {
                        sink.add(start, close + 3, .string, text)
                        i = close + 3
                    } else {
                        pending = (start, v)
                        i = line.end
                    }
                    continue
                }
                let quotedKey = expectKey
                i += 1
                while i < line.end {
                    let c = text.v(i)
                    if v == 34 && c == 92 { i += 2; continue }
                    if c == v { i += 1; break }
                    if isLineBreak(c) { break }
                    i += 1
                }
                sink.add(start, min(i, line.end), quotedKey ? .key : .string, text)
                if quotedKey { expectKey = false }
                continue
            }
            if v == 123 || v == 125 || v == 44 || v == 91 || v == 93 || v == 61 {
                if v == 123 || v == 44 { expectKey = true }
                if v == 125 || v == 61 { expectKey = false }
                if v == 91 || v == 123 { bracketDepth += 1 }
                if v == 93 || v == 125 { bracketDepth = max(0, bracketDepth - 1) }
                sink.add(i, i + 1, .punctuation, text)
                i += 1
                continue
            }
            if expectKey && (isWordStart(v) || v == 34 || v == 39) {
                let start = i
                while i < line.end {
                    let c = text.v(i)
                    if isASCIISpace(c) || c == 61 || c == 125 || c == 44 || c == 46 { break }
                    i += 1
                }
                if i > start { sink.add(start, i, .key, text) }
                expectKey = false
                continue
            }
            if isDigit(v) || ((v == 45 || v == 43) && i + 1 < line.end && isDigit(text.v(i + 1))) {
                let start = i
                if v == 45 || v == 43 { i += 1 }
                while i < line.end {
                    let c = text.v(i)
                    if isDigit(c) || isASCIIAlpha(c) || c == 95 || c == 46 || c == 58 || c == 43 || c == 45 {
                        i += 1
                    } else { break }
                }
                sink.add(start, i, .number, text)
                continue
            }
            if isASCIIAlpha(v) {
                let start = i
                while i < line.end && (isASCIIAlpha(text.v(i)) || isDigit(text.v(i)) || text.v(i) == 95) { i += 1 }
                let word = String(String.UnicodeScalarView(text.scalars[start..<i]))
                if ["true", "false", "inf", "nan"].contains(word) {
                    sink.add(start, i, .literal, text)
                }
                continue
            }
            i += 1
        }
    }
    if let open = pending {
        sink.add(open.start, text.count, .string, text)
    }
}

// MARK: INI

private func lexINI(_ text: RuneText, _ sink: inout SpanSink,
                    _ cancellation: PreviewHighlightCancellation) throws {
    var cursor = LineCursor(text)
    var steps = 0
    while let line = cursor.next() {
        try checkCancellation(steps, cancellation)
        steps += 1
        var i = line.start
        while i < line.end && isASCIISpace(text.v(i)) { i += 1 }
        if i >= line.end { continue }
        let first = text.v(i)
        if first == 59 || first == 35 || first == 33 {
            sink.add(i, line.end, .comment, text)
            continue
        }
        if first == 91 { // [section]
            let start = i
            var close = i + 1
            while close < line.end && text.v(close) != 93 { close += 1 }
            sink.add(start, start + 1, .punctuation, text)
            if close > i + 1 { sink.add(i + 1, close, .key, text) }
            if close < line.end {
                sink.add(close, close + 1, .punctuation, text)
                var k = close + 1
                while k < line.end && isASCIISpace(text.v(k)) { k += 1 }
                if k < line.end, text.v(k) == 59 || text.v(k) == 35 {
                    sink.add(k, line.end, .comment, text)
                }
            }
            continue
        }
        var separator: Int?
        var q = i
        while q < line.end {
            let c = text.v(q)
            if c == 59 || c == 35 { break }
            if c == 61 || c == 58 { separator = q; break }
            q += 1
        }
        guard let separator else {
            var k = i
            while k < line.end {
                let c = text.v(k)
                if (c == 59 || c == 35) && (k == i || isASCIISpace(text.v(k - 1))) {
                    sink.add(k, line.end, .comment, text)
                    break
                }
                k += 1
            }
            continue
        }
        var keyEnd = separator
        while keyEnd > i && isASCIISpace(text.v(keyEnd - 1)) { keyEnd -= 1 }
        if keyEnd > i { sink.add(i, keyEnd, .key, text) }
        sink.add(separator, separator + 1, .punctuation, text)
        var j = separator + 1
        while j < line.end {
            let v = text.v(j)
            if isASCIISpace(v) { j += 1; continue }
            if (v == 59 || v == 35) && (j == separator + 1 || isASCIISpace(text.v(j - 1))) {
                sink.add(j, line.end, .comment, text)
                break
            }
            if v == 34 || v == 39 {
                let start = j
                let quote = v
                j += 1
                while j < line.end {
                    let c = text.v(j)
                    if quote == 34 && c == 92 { j += 2; continue }
                    if c == quote { j += 1; break }
                    j += 1
                }
                sink.add(start, min(j, line.end), .string, text)
                continue
            }
            if v == 36 && j + 1 < line.end && (isASCIIAlpha(text.v(j + 1)) || text.v(j + 1) == 123) {
                let start = j
                j += 1
                if text.v(j) == 123 {
                    while j < line.end && text.v(j) != 125 { j += 1 }
                    if j < line.end { j += 1 }
                } else {
                    while j < line.end && (isASCIIAlpha(text.v(j)) || isDigit(text.v(j)) || text.v(j) == 95) { j += 1 }
                }
                sink.add(start, j, .variable, text)
                continue
            }
            if isDigit(v) || (v == 45 && j + 1 < line.end && isDigit(text.v(j + 1))) {
                let start = j
                if v == 45 { j += 1 }
                while j < line.end && (isDigit(text.v(j)) || text.v(j) == 46) { j += 1 }
                sink.add(start, j, .number, text)
                continue
            }
            if isASCIIAlpha(v) {
                let start = j
                while j < line.end && (isASCIIAlpha(text.v(j)) || isDigit(text.v(j))) { j += 1 }
                let word = String(String.UnicodeScalarView(text.scalars[start..<j])).lowercased()
                if word == "true" || word == "false" || word == "yes" || word == "no" || word == "on" || word == "off" {
                    sink.add(start, j, .literal, text)
                }
                continue
            }
            j += 1
        }
    }
}

// MARK: Shell

private let shellReserved: Set<String> = [
    "if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done",
    "case", "esac", "in", "function", "select", "time", "coproc", "return", "exit"
]
private let shellBuiltins: Set<String> = [
    "break", "continue", "eval", "exec", "export", "local", "readonly", "declare",
    "typeset", "unset", "set", "shift", "trap", "source", "alias", "unalias",
    "cd", "pwd", "echo", "printf", "read", "test", "true", "false", "command",
    "builtin", "let", "getopts", "hash", "type", "umask", "ulimit", "wait"
]
private let shellCommandStarters: Set<String> = [
    "if", "then", "else", "elif", "while", "until", "do", "time", "coproc", "!"
]

private let shellSpecialVariables: Set<UInt32> = [63, 36, 35, 64, 42, 33, 45, 48]

private func shellVariableEnd(_ text: RuneText, at dollar: Int, limit: Int) -> Int? {
    guard dollar + 1 < limit else { return nil }
    let next = text.v(dollar + 1)
    if next == 123 { // ${
        var i = dollar + 2
        var depth = 1
        while i < limit {
            let c = text.v(i)
            if c == 123 { depth += 1 }
            if c == 125 {
                depth -= 1
                if depth == 0 { return i + 1 }
            }
            if isLineBreak(c) { return nil }
            i += 1
        }
        return nil
    }
    if next == 40 { // $(
        var i = dollar + 2
        var depth = 1
        while i < limit {
            let c = text.v(i)
            if c == 40 { depth += 1 }
            if c == 41 {
                depth -= 1
                if depth == 0 { return i + 1 }
            }
            if isLineBreak(c) { return nil }
            i += 1
        }
        return nil
    }
    if isASCIIAlpha(next) || next == 95 {
        var i = dollar + 2
        while i < limit && (isASCIIAlpha(text.v(i)) || isDigit(text.v(i)) || text.v(i) == 95) { i += 1 }
        return i
    }
    if isDigit(next) {
        return dollar + 2
    }
    if shellSpecialVariables.contains(next) { // ? $ # @ * ! - 0
        return dollar + 2
    }
    return nil
}

private func lexShell(_ text: RuneText, _ sink: inout SpanSink,
                      _ cancellation: PreviewHighlightCancellation) throws {
    var i = 0
    let n = text.count
    var atCommandStart = true
    var wordStart = true
    var steps = 0
    while i < n {
        try checkCancellation(steps, cancellation)
        steps += 1
        let v = text.v(i)
        if v == 32 || v == 9 { i += 1; wordStart = true; continue }
        if isLineBreak(v) { i += 1; atCommandStart = true; wordStart = true; continue }
        if v == 35 && wordStart { // comment begins at a word boundary
            let start = i
            while i < n && !isLineBreak(text.v(i)) { i += 1 }
            sink.add(start, i, .comment, text)
            continue
        }
        if v == 39 { // '...'
            let start = i
            i += 1
            while i < n && text.v(i) != 39 { i += 1 }
            if i < n { i += 1 }
            sink.add(start, i, .string, text)
            atCommandStart = false
            wordStart = false
            continue
        }
        if v == 34 { // "..." with variables
            let quoteStart = i
            i += 1
            var segment = quoteStart
            while i < n {
                let c = text.v(i)
                if c == 92 {
                    i += 2
                    continue
                }
                if c == 34 {
                    i += 1
                    break
                }
                if c == 36 {
                    if let end = shellVariableEnd(text, at: i, limit: n) {
                        if i > segment { sink.add(segment, i, .string, text) }
                        sink.add(i, end, .variable, text)
                        i = end
                        segment = i
                        continue
                    }
                }
                i += 1
            }
            if i > segment { sink.add(segment, i, .string, text) }
            atCommandStart = false
            wordStart = false
            continue
        }
        if v == 96 { // backtick
            let start = i
            i += 1
            while i < n {
                if text.v(i) == 92 { i += 2; continue }
                if text.v(i) == 96 { i += 1; break }
                i += 1
            }
            sink.add(start, min(i, n), .string, text)
            atCommandStart = false
            wordStart = false
            continue
        }
        if v == 36 { // $ outside quotes
            if i + 1 < n && text.v(i + 1) == 39 { // $'...'
                let start = i
                i += 2
                while i < n {
                    if text.v(i) == 92 { i += 2; continue }
                    if text.v(i) == 39 { i += 1; break }
                    i += 1
                }
                sink.add(start, min(i, n), .string, text)
                atCommandStart = false
                wordStart = false
                continue
            }
            if i + 1 < n && text.v(i + 1) == 34 { // $"..." -> treat as double quoted
                i += 1
                continue
            }
            if let end = shellVariableEnd(text, at: i, limit: n) {
                sink.add(i, end, .variable, text)
                i = end
                atCommandStart = false
                wordStart = false
                continue
            }
            sink.add(i, i + 1, .punctuation, text)
            i += 1
            continue
        }
        if isWordStart(v) && v < 128 {
            let start = i
            while i < n && (isWordContinue(text.v(i)) && text.v(i) < 128) { i += 1 }
            let word = String(String.UnicodeScalarView(text.scalars[start..<i]))
            if i < n && text.v(i) == 61 { // NAME=value assignment
                sink.add(start, i, .variable, text)
                sink.add(i, i + 1, .punctuation, text)
                i += 1
                atCommandStart = false
                wordStart = false
                continue
            }
            if (atCommandStart && shellReserved.contains(word)) || word == "in" {
                sink.add(start, i, .keyword, text)
                if atCommandStart { atCommandStart = shellCommandStarters.contains(word) }
            } else if atCommandStart && shellBuiltins.contains(word) {
                sink.add(start, i, .keyword, text)
                atCommandStart = false
            } else {
                atCommandStart = false
            }
            wordStart = false
            continue
        }
        if v == 33 && atCommandStart { // `! command`
            sink.add(i, i + 1, .keyword, text)
            i += 1
            wordStart = true
            continue
        }
        if [124, 38, 59, 40, 123].contains(v) { // | & ; ( {
            let doubled = (v == 38 || v == 124) && i + 1 < n && text.v(i + 1) == v
            sink.add(i, i + (doubled ? 2 : 1), .punctuation, text)
            i += doubled ? 2 : 1
            atCommandStart = true
            wordStart = true
            continue
        }
        if [41, 125, 60, 62, 91, 93].contains(v) { // ) } < > [ ]
            sink.add(i, i + 1, .punctuation, text)
            i += 1
            atCommandStart = false
            wordStart = true
            continue
        }
        if isDigit(v) {
            let start = i
            while i < n && isDigit(text.v(i)) { i += 1 }
            sink.add(start, i, .number, text)
            wordStart = false
            continue
        }
        // Unquoted non-reserved text (including Chinese) stays plain.
        i += 1
        wordStart = false
        if v != 45 && v != 46 && v != 47 { atCommandStart = false }
    }
}

// MARK: Logs

private let logLevelMap: [String: PreviewTokenKind] = [
    "TRACE": .logTrace,
    "DEBUG": .logDebug, "DBG": .logDebug,
    "INFO": .logInfo, "INFORMATION": .logInfo,
    "NOTICE": .logNotice,
    "WARN": .logWarn, "WARNING": .logWarn,
    "ERROR": .logError, "ERR": .logError, "SEVERE": .logError,
    "FATAL": .logFatal, "CRITICAL": .logFatal, "CRIT": .logFatal,
    "ALERT": .logFatal, "EMERG": .logFatal, "EMERGENCY": .logFatal, "PANIC": .logFatal
]

private func isAllUpperASCII(_ text: RuneText, _ start: Int, _ end: Int) -> Bool {
    var hasLetter = false
    for i in start..<end {
        let v = text.v(i)
        if v >= 97 && v <= 122 { return false }
        if v >= 65 && v <= 90 { hasLetter = true }
    }
    return hasLetter
}

private func lexLog(_ text: RuneText, _ sink: inout SpanSink,
                    _ cancellation: PreviewHighlightCancellation) throws {
    var cursor = LineCursor(text)
    var steps = 0
    while let line = cursor.next() {
        try checkCancellation(steps, cancellation)
        steps += 1
        var i = line.start
        // Leading timestamp (ISO-8601, syslog, or time-of-day), allowing a
        // leading bracket such as `[2026-…]`.
        var tsStart = i
        while tsStart < line.end && (text.v(tsStart) == 32 || text.v(tsStart) == 9 || text.v(tsStart) == 91) {
            tsStart += 1
        }
        if let tsEnd = logTimestampEnd(text, at: tsStart, limit: line.end) {
            sink.add(tsStart, tsEnd, .timestamp, text)
        }
        while i < line.end {
            try checkCancellation(steps, cancellation)
            steps += 1
            let v = text.v(i)
            if v == 34 || v == 39 { // quoted text: levels inside it are not log levels
                let start = i
                let quote = v
                i += 1
                while i < line.end {
                    let c = text.v(i)
                    if c == 92 { i += 2; continue }
                    if c == quote { i += 1; break }
                    i += 1
                }
                sink.add(start, min(i, line.end), .string, text)
                continue
            }
            if isASCIIAlpha(v) {
                let start = i
                while i < line.end && (isASCIIAlpha(text.v(i)) || text.v(i) == 95) { i += 1 }
                let token = String(String.UnicodeScalarView(text.scalars[start..<i]))
                let upper = token.uppercased()
                if let kind = logLevelMap[upper] {
                    let allUpper = isAllUpperASCII(text, start, i)
                    var back = start - 1
                    while back >= line.start && (text.v(back) == 32 || text.v(back) == 9) { back -= 1 }
                    var context = back < line.start // first word on the line
                    if back >= line.start {
                        let prev = text.v(back)
                        context = prev == 91 || prev == 61 || prev == 58 || prev == 40 // [ = : (
                            || prev == 34 || prev == 39
                    }
                    if allUpper || context {
                        sink.add(start, i, kind, text)
                    }
                }
                continue
            }
            i += 1
        }
    }
}

private func logTimestampEnd(_ text: RuneText, at start: Int, limit: Int) -> Int? {
    guard start < limit else { return nil }
    // HH:MM:SS(.mmm)? optionally after a date/time prefix.
    func matchTime(_ i: Int) -> Int? {
        guard i + 8 <= limit,
              isDigit(text.v(i)), isDigit(text.v(i + 1)),
              text.v(i + 2) == 58,
              isDigit(text.v(i + 3)), isDigit(text.v(i + 4)),
              text.v(i + 5) == 58,
              isDigit(text.v(i + 6)), isDigit(text.v(i + 7)) else { return nil }
        var j = i + 8
        if j + 1 < limit && (text.v(j) == 46 || text.v(j) == 44) && isDigit(text.v(j + 1)) {
            j += 1
            while j < limit && isDigit(text.v(j)) { j += 1 }
        }
        return j
    }
    // YYYY-MM-DD[T ]HH:MM:SS…
    if start + 19 <= limit,
       isDigit(text.v(start)), isDigit(text.v(start + 1)), isDigit(text.v(start + 2)), isDigit(text.v(start + 3)),
       text.v(start + 4) == 45,
       isDigit(text.v(start + 5)), isDigit(text.v(start + 6)),
       text.v(start + 7) == 45,
       isDigit(text.v(start + 8)), isDigit(text.v(start + 9)),
       text.v(start + 10) == 84 || text.v(start + 10) == 116 || text.v(start + 10) == 32,
       let timeEnd = matchTime(start + 11) {
        var j = timeEnd
        // timezone suffix: Z / z / ±HH:MM / ±HHMM
        if j < limit && (text.v(j) == 90 || text.v(j) == 122) { return j + 1 }
        if j + 2 < limit && (text.v(j) == 43 || text.v(j) == 45), isDigit(text.v(j + 1)) {
            j += 1
            while j < limit && (isDigit(text.v(j)) || text.v(j) == 58) { j += 1 }
            return j
        }
        return j
    }
    // Date only at start is treated as a timestamp only when followed by space.
    if start + 10 <= limit,
       isDigit(text.v(start)), isDigit(text.v(start + 1)), isDigit(text.v(start + 2)), isDigit(text.v(start + 3)),
       text.v(start + 4) == 45, isDigit(text.v(start + 5)), isDigit(text.v(start + 6)),
       text.v(start + 7) == 45, isDigit(text.v(start + 8)), isDigit(text.v(start + 9)),
       start + 10 == limit || text.v(start + 10) == 32 || text.v(start + 10) == 9 {
        return start + 10
    }
    // Syslog: Mon DD HH:MM:SS
    if start + 15 <= limit {
        let months: [[UInt8]] = [[74, 97, 110], [70, 101, 98], [77, 97, 114], [65, 112, 114],
                                 [77, 97, 121], [74, 117, 110], [74, 117, 108], [65, 117, 103],
                                 [83, 101, 112], [79, 99, 116], [78, 111, 118], [68, 101, 99]]
        if months.contains(where: { scalarsEqual(text, start, $0) }), text.v(start + 3) == 32 {
            let day = start + 4
            var timeStart: Int?
            if text.v(day) == 32 {
                if isDigit(text.v(day + 1)), text.v(day + 2) == 32 { timeStart = day + 3 }
            } else if isDigit(text.v(day)) {
                if text.v(day + 1) == 32 { timeStart = day + 2 }
                else if isDigit(text.v(day + 1)), text.v(day + 2) == 32 { timeStart = day + 3 }
            }
            if let timeStart, let end = matchTime(timeStart) { return end }
        }
    }
    return matchTime(start)
}

// MARK: C-like family

private struct CLikeConfig {
    let keywords: Set<String>
    let literals: Set<String>
    let lineComment: String?
    let blockComment: Bool
    let nestedBlockComment: Bool
    let templateLiteral: Bool
    let rawBacktick: Bool
    let singleQuoteIsString: Bool
    let charLiteral: Bool
    let multilineDoubleQuote: Bool
    let preprocessor: Bool
    let atAttribute: Bool
    let rustAttributes: Bool
    let rustLifetimes: Bool

    static let javascript = CLikeConfig(
        keywords: ["abstract", "arguments", "as", "async", "await", "break", "case", "catch", "class",
                   "const", "continue", "debugger", "declare", "default", "delete", "do", "else",
                   "enum", "export", "extends", "finally", "for", "from", "function", "get", "if",
                   "implements", "import", "in", "instanceof", "interface", "keyof", "let", "module",
                   "namespace", "new", "of", "package", "private", "protected", "public", "readonly",
                   "return", "satisfies", "set", "static", "super", "switch", "this", "throw", "try",
                   "type", "typeof", "var", "void", "while", "with", "yield", "infer", "asserts"],
        literals: ["true", "false", "null", "undefined", "NaN", "Infinity"],
        lineComment: "//", blockComment: true, nestedBlockComment: false, templateLiteral: true,
        rawBacktick: false, singleQuoteIsString: true, charLiteral: false,
        multilineDoubleQuote: false, preprocessor: false, atAttribute: false,
        rustAttributes: false, rustLifetimes: false)

    static var typescript: CLikeConfig { javascript }

    static let c = CLikeConfig(
        keywords: ["auto", "break", "case", "char", "const", "continue", "default", "do", "double",
                   "else", "enum", "extern", "float", "for", "goto", "if", "inline", "int", "long",
                   "register", "restrict", "return", "short", "signed", "sizeof", "static", "struct",
                   "switch", "typedef", "union", "unsigned", "void", "volatile", "while", "_Bool",
                   "_Complex", "_Imaginary", "_Alignas", "_Alignof", "_Atomic", "_Generic", "_Noreturn",
                   "_Static_assert", "_Thread_local"],
        literals: ["true", "false", "NULL"],
        lineComment: "//", blockComment: true, nestedBlockComment: false, templateLiteral: false,
        rawBacktick: false, singleQuoteIsString: false, charLiteral: true,
        multilineDoubleQuote: false, preprocessor: true, atAttribute: false,
        rustAttributes: false, rustLifetimes: false)

    static let cpp = CLikeConfig(
        keywords: ["alignas", "alignof", "and", "and_eq", "asm", "auto", "bitand", "bitor", "bool",
                   "break", "case", "catch", "char", "char8_t", "char16_t", "char32_t", "class",
                   "compl", "concept", "const", "consteval", "constexpr", "constinit", "const_cast",
                   "continue", "co_await", "co_return", "co_yield", "decltype", "default", "delete",
                   "do", "double", "dynamic_cast", "else", "enum", "explicit", "export", "extern",
                   "false", "float", "for", "friend", "goto", "if", "inline", "int", "long",
                   "mutable", "namespace", "new", "noexcept", "not", "not_eq", "nullptr", "operator",
                   "or", "or_eq", "private", "protected", "public", "register", "reinterpret_cast",
                   "requires", "return", "short", "signed", "sizeof", "static", "static_assert",
                   "static_cast", "struct", "switch", "template", "this", "thread_local", "throw",
                   "try", "typedef", "typeid", "typename", "union", "unsigned", "using", "virtual",
                   "void", "volatile", "wchar_t", "while", "xor", "xor_eq", "override", "final"],
        literals: ["true", "false", "nullptr", "NULL"],
        lineComment: "//", blockComment: true, nestedBlockComment: false, templateLiteral: false,
        rawBacktick: false, singleQuoteIsString: false, charLiteral: true,
        multilineDoubleQuote: false, preprocessor: true, atAttribute: false,
        rustAttributes: false, rustLifetimes: false)

    static let java = CLikeConfig(
        keywords: ["abstract", "assert", "boolean", "break", "byte", "case", "catch", "char", "class",
                   "const", "continue", "default", "do", "double", "else", "enum", "extends", "final",
                   "finally", "float", "for", "goto", "if", "implements", "import", "instanceof",
                   "int", "interface", "long", "native", "new", "package", "private", "protected",
                   "public", "record", "return", "sealed", "short", "static", "strictfp", "super",
                   "switch", "synchronized", "this", "throw", "throws", "transient", "try", "var",
                   "void", "volatile", "while", "yield", "permits"],
        literals: ["true", "false", "null"],
        lineComment: "//", blockComment: true, nestedBlockComment: false, templateLiteral: false,
        rawBacktick: false, singleQuoteIsString: false, charLiteral: true,
        multilineDoubleQuote: false, preprocessor: false, atAttribute: true,
        rustAttributes: false, rustLifetimes: false)

    static let kotlin = CLikeConfig(
        keywords: ["abstract", "actual", "annotation", "as", "break", "by", "catch", "class",
                   "companion", "const", "constructor", "continue", "crossinline", "data", "do",
                   "else", "enum", "expect", "external", "final", "finally", "for", "fun", "get",
                   "if", "import", "in", "infix", "init", "inline", "inner", "interface", "internal",
                   "is", "lateinit", "noinline", "object", "open", "operator", "out", "override",
                   "package", "private", "protected", "public", "reified", "return", "sealed", "set",
                   "super", "suspend", "tailrec", "this", "throw", "try", "typealias", "typeof",
                   "val", "var", "vararg", "when", "where", "while"],
        literals: ["true", "false", "null"],
        lineComment: "//", blockComment: true, nestedBlockComment: true, templateLiteral: false,
        rawBacktick: false, singleQuoteIsString: false, charLiteral: true,
        multilineDoubleQuote: true, preprocessor: false, atAttribute: true,
        rustAttributes: false, rustLifetimes: false)

    static let swift = CLikeConfig(
        keywords: ["associatedtype", "async", "await", "actor", "any", "some", "as", "break", "case",
                   "catch", "class", "continue", "default", "defer", "deinit", "do", "else", "enum",
                   "extension", "fallthrough", "fileprivate", "for", "func", "guard", "if", "import",
                   "in", "init", "inout", "internal", "is", "let", "open", "operator", "private",
                   "protocol", "public", "repeat", "rethrows", "return", "static", "struct",
                   "subscript", "super", "switch", "throw", "throws", "try", "typealias", "var",
                   "where", "while"],
        literals: ["true", "false", "nil"],
        lineComment: "//", blockComment: true, nestedBlockComment: true, templateLiteral: false,
        rawBacktick: false, singleQuoteIsString: false, charLiteral: false,
        multilineDoubleQuote: true, preprocessor: false, atAttribute: true,
        rustAttributes: false, rustLifetimes: false)

    static let rust = CLikeConfig(
        keywords: ["as", "async", "await", "break", "const", "continue", "crate", "dyn", "else",
                   "enum", "extern", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod",
                   "move", "mut", "pub", "ref", "return", "self", "Self", "static", "struct",
                   "super", "trait", "type", "unsafe", "use", "where", "while"],
        literals: ["true", "false"],
        lineComment: "//", blockComment: true, nestedBlockComment: true, templateLiteral: false,
        rawBacktick: false, singleQuoteIsString: false, charLiteral: true,
        multilineDoubleQuote: false, preprocessor: false, atAttribute: false,
        rustAttributes: true, rustLifetimes: true)

    static let go = CLikeConfig(
        keywords: ["break", "case", "chan", "const", "continue", "default", "defer", "else",
                   "fallthrough", "for", "func", "go", "goto", "if", "import", "interface", "map",
                   "package", "range", "return", "select", "struct", "switch", "type", "var",
                   "bufio", "copy", "delete", "len", "cap", "make", "new", "append", "close",
                   "panic", "recover", "print", "println", "complex", "real", "imag"],
        literals: ["true", "false", "nil", "iota"],
        lineComment: "//", blockComment: true, nestedBlockComment: false, templateLiteral: false,
        rawBacktick: true, singleQuoteIsString: false, charLiteral: true,
        multilineDoubleQuote: false, preprocessor: false, atAttribute: false,
        rustAttributes: false, rustLifetimes: false)
}

private func lexCLike(_ text: RuneText, _ sink: inout SpanSink,
                      _ cancellation: PreviewHighlightCancellation, _ config: CLikeConfig) throws {
    let n = text.count
    var i = 0
    var lineOnlyWhitespace = true
    var steps = 0
    while i < n {
        try checkCancellation(steps, cancellation)
        steps += 1
        let v = text.v(i)
        if isLineBreak(v) { lineOnlyWhitespace = true; i += 1; continue }
        if isASCIISpace(v) { i += 1; continue }
        // Comments.
        if config.lineComment != nil, v == 47, i + 1 < n, text.v(i + 1) == 47 {
            let start = i
            while i < n && !isLineBreak(text.v(i)) { i += 1 }
            sink.add(start, i, .comment, text)
            continue
        }
        if config.blockComment, v == 47, i + 1 < n, text.v(i + 1) == 42 {
            let start = i
            i += 2
            var depth = 1
            while i < n {
                try checkCancellation(steps, cancellation)
                steps += 1
                if config.nestedBlockComment, i + 1 < n, text.v(i) == 47, text.v(i + 1) == 42 {
                    depth += 1
                    i += 2
                    continue
                }
                if i + 1 < n, text.v(i) == 42, text.v(i + 1) == 47 {
                    depth -= 1
                    i += 2
                    if depth == 0 { break }
                    continue
                }
                i += 1
            }
            sink.add(start, i, .comment, text)
            lineOnlyWhitespace = false
            continue
        }
        // C/C++ preprocessor directive at the start of a line.
        if config.preprocessor, v == 35, lineOnlyWhitespace {
            let start = i
            i += 1
            while i < n && isASCIIAlpha(text.v(i)) { i += 1 }
            sink.add(start, i, .keyword, text)
            var k = i
            while k < n && isASCIISpace(text.v(k)) { k += 1 }
            if k < n, text.v(k) == 60 { // <header>
                var e = k + 1
                while e < n && text.v(e) != 62 && !isLineBreak(text.v(e)) { e += 1 }
                if e < n, text.v(e) == 62 {
                    sink.add(k, e + 1, .string, text)
                    i = e + 1
                }
            }
            lineOnlyWhitespace = false
            continue
        }
        // Rust attributes: #[...] or #![...]
        if config.rustAttributes, v == 35 {
            var k = i + 1
            if k < n, text.v(k) == 33 { k += 1 }
            if k < n, text.v(k) == 91 {
                let start = i
                var depth = 1
                k += 1
                while k < n && depth > 0 {
                    if text.v(k) == 91 { depth += 1 }
                    if text.v(k) == 93 { depth -= 1 }
                    if isLineBreak(text.v(k)) { break }
                    k += 1
                }
                sink.add(start, k, .attribute, text)
                i = k
                lineOnlyWhitespace = false
                continue
            }
        }
        // @Annotation / @decorator / Swift @attr
        if config.atAttribute, v == 64 {
            let start = i
            var k = i + 1
            if k < n && text.v(k) == 64 { k += 1 } // Kotlin @file:@ annotation forms rarely; keep simple
            if k < n && isWordStart(text.v(k)) {
                while k < n && isWordContinue(text.v(k)) { k += 1 }
                sink.add(start, k, .attribute, text)
                i = k
                lineOnlyWhitespace = false
                continue
            }
        }
        // Multiline double-quoted string (Swift/Kotlin).
        if config.multilineDoubleQuote, v == 34, scalarsEqual(text, i, [34, 34, 34]) {
            let start = i
            i += 3
            while i < n {
                try checkCancellation(steps, cancellation)
                steps += 1
                if i + 2 < n, scalarsEqual(text, i, [34, 34, 34]) {
                    i += 3
                    break
                }
                if text.v(i) == 92 { i += 2; continue }
                i += 1
            }
            sink.add(start, i, .string, text)
            lineOnlyWhitespace = false
            continue
        }
        // Backtick template literal (JS/TS) or raw string (Go).
        if v == 96, config.templateLiteral || config.rawBacktick {
            let start = i
            i += 1
            while i < n {
                try checkCancellation(steps, cancellation)
                steps += 1
                let c = text.v(i)
                if config.rawBacktick {
                    if c == 96 { i += 1; break }
                    i += 1
                } else {
                    if c == 92 { i += 2; continue }
                    if c == 96 { i += 1; break }
                    if c == 36 && i + 1 < n && text.v(i + 1) == 123 { // ${ ... } still string colored
                        var depth = 1
                        i += 2
                        while i < n && depth > 0 {
                            if text.v(i) == 123 { depth += 1 }
                            if text.v(i) == 125 { depth -= 1 }
                            if text.v(i) == 96 { break }
                            i += 1
                        }
                        continue
                    }
                    i += 1
                }
            }
            sink.add(start, min(i, n), .string, text)
            lineOnlyWhitespace = false
            continue
        }
        if v == 34 { // "..."
            let start = i
            i += 1
            while i < n {
                let c = text.v(i)
                if c == 92 { i += 2; continue }
                if c == 34 { i += 1; break }
                if isLineBreak(c) && !config.multilineDoubleQuote { break }
                i += 1
            }
            sink.add(start, min(i, n), .string, text)
            lineOnlyWhitespace = false
            continue
        }
        if v == 39 {
            let start = i
            if config.singleQuoteIsString {
                i += 1
                while i < n {
                    let c = text.v(i)
                    if c == 92 { i += 2; continue }
                    if c == 39 { i += 1; break }
                    if isLineBreak(c) { break }
                    i += 1
                }
                sink.add(start, min(i, n), .string, text)
                lineOnlyWhitespace = false
                continue
            }
            if config.charLiteral, let end = charLiteralEnd(text, at: i, limit: n) {
                sink.add(start, end, .string, text)
                i = end
                lineOnlyWhitespace = false
                continue
            }
            if config.charLiteral, config.rustLifetimes, i + 1 < n, isWordStart(text.v(i + 1)) {
                // A lifetime (`'a`, `'static`), not a char literal.
                var k = i + 1
                while k < n && (isASCIIAlpha(text.v(k)) || isDigit(text.v(k)) || text.v(k) == 95) { k += 1 }
                sink.add(start, k, .attribute, text)
                i = k
                lineOnlyWhitespace = false
                continue
            }
            sink.add(start, i + 1, .punctuation, text)
            i += 1
            continue
        }
        if isDigit(v) || (v == 46 && i + 1 < n && isDigit(text.v(i + 1))) {
            let start = i
            if v == 48 && i + 1 < n && (text.v(i + 1) == 120 || text.v(i + 1) == 88) {
                i += 2
                while i < n && (isHex(text.v(i)) || text.v(i) == 95) { i += 1 }
            } else if v == 48 && i + 1 < n && (text.v(i + 1) == 98 || text.v(i + 1) == 66) {
                i += 2
                while i < n && (text.v(i) == 48 || text.v(i) == 49 || text.v(i) == 95) { i += 1 }
            } else if v == 48 && i + 1 < n && (text.v(i + 1) == 111 || text.v(i + 1) == 79) {
                i += 2
                while i < n && ((text.v(i) >= 48 && text.v(i) <= 55) || text.v(i) == 95) { i += 1 }
            } else {
                while i < n && (isDigit(text.v(i)) || text.v(i) == 95) { i += 1 }
                if i < n, text.v(i) == 46, i + 1 < n, isDigit(text.v(i + 1)) {
                    i += 1
                    while i < n && (isDigit(text.v(i)) || text.v(i) == 95) { i += 1 }
                }
                if i < n, text.v(i) == 101 || text.v(i) == 69 {
                    let mark = i
                    i += 1
                    if i < n, text.v(i) == 43 || text.v(i) == 45 { i += 1 }
                    if i < n, isDigit(text.v(i)) {
                        while i < n && isDigit(text.v(i)) { i += 1 }
                    } else {
                        i = mark
                    }
                }
            }
            while i < n && (isASCIIAlpha(text.v(i)) || isDigit(text.v(i)) || text.v(i) == 95) { i += 1 }
            sink.add(start, i, .number, text)
            lineOnlyWhitespace = false
            continue
        }
        if isWordStart(v) && v < 128 {
            let start = i
            while i < n && isWordContinue(text.v(i)) && text.v(i) < 128 { i += 1 }
            let word = String(String.UnicodeScalarView(text.scalars[start..<i]))
            if config.literals.contains(word) {
                sink.add(start, i, .literal, text)
            } else if config.keywords.contains(word) {
                sink.add(start, i, .keyword, text)
            }
            lineOnlyWhitespace = false
            continue
        }
        if v == 123 || v == 125 || v == 40 || v == 41 || v == 91 || v == 93 || v == 59 ||
            v == 44 || v == 46 || v == 58 || v == 61 || v == 43 || v == 45 || v == 42 ||
            v == 47 || v == 37 || v == 60 || v == 62 || v == 33 || v == 38 || v == 124 ||
            v == 94 || v == 126 || v == 63 {
            sink.add(i, i + 1, .punctuation, text)
            lineOnlyWhitespace = false
        }
        i += 1
        lineOnlyWhitespace = false
    }
}

private func charLiteralEnd(_ text: RuneText, at start: Int, limit: Int) -> Int? {
    guard start + 2 < limit, text.v(start) == 39 else { return nil }
    let first = start + 1
    if text.v(first) == 92 { // escape sequence: bounded before the line ends
        var i = first + 1
        var bound = 0
        while i < limit && bound < 10 && text.v(i) != 39 && !isLineBreak(text.v(i)) {
            i += 1
            bound += 1
        }
        return i < limit && text.v(i) == 39 ? i + 1 : nil
    }
    guard !isLineBreak(text.v(first)), text.v(first) != 39 else { return nil }
    let close = first + 1
    return close < limit && text.v(close) == 39 ? close + 1 : nil
}

// MARK: Python

private let pythonKeywords: Set<String> = [
    "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif",
    "else", "except", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda",
    "nonlocal", "not", "or", "pass", "raise", "return", "try", "while", "with", "yield"
]
private let pythonLiterals: Set<String> = ["True", "False", "None"]

private func pythonStringStart(_ text: RuneText, at i: Int, limit: Int) -> (quoteIndex: Int, prefixLength: Int, quote: UInt32)? {
    var j = i
    var prefix = 0
    while j < limit && prefix < 2 {
        let v = text.v(j)
        if v == 114 || v == 82 || v == 98 || v == 66 || v == 102 || v == 70 || v == 117 || v == 85 {
            j += 1
            prefix += 1
        } else {
            break
        }
    }
    guard j < limit, text.v(j) == 34 || text.v(j) == 39 else { return nil }
    return (j, prefix, text.v(j))
}

private func lexPython(_ text: RuneText, _ sink: inout SpanSink,
                       _ cancellation: PreviewHighlightCancellation) throws {
    let n = text.count
    var i = 0
    var steps = 0
    while i < n {
        try checkCancellation(steps, cancellation)
        steps += 1
        let v = text.v(i)
        if isLineBreak(v) || isASCIISpace(v) { i += 1; continue }
        if v == 35 { // #
            let start = i
            while i < n && !isLineBreak(text.v(i)) { i += 1 }
            sink.add(start, i, .comment, text)
            continue
        }
        if v == 64 { // @decorator
            let start = i
            var k = i + 1
            while k < n && (isWordContinue(text.v(k)) && text.v(k) < 128 || text.v(k) == 46) { k += 1 }
            if k > i + 1 {
                sink.add(start, k, .attribute, text)
                i = k
                continue
            }
        }
        if let startInfo = pythonStringStart(text, at: i, limit: n) {
            let start = i
            let quote = startInfo.quote
            let q = startInfo.quoteIndex
            let triple = q + 2 < n && text.v(q + 1) == quote && text.v(q + 2) == quote
            i = q + (triple ? 3 : 1)
            while i < n {
                try checkCancellation(steps, cancellation)
                steps += 1
                let c = text.v(i)
                if c == 92 {
                    i += 2
                    continue
                }
                if triple {
                    if c == quote && i + 2 < n && text.v(i + 1) == quote && text.v(i + 2) == quote {
                        i += 3
                        break
                    }
                } else {
                    if c == quote { i += 1; break }
                    if isLineBreak(c) { break }
                }
                i += 1
            }
            sink.add(start, min(i, n), .string, text)
            continue
        }
        if isDigit(v) || (v == 46 && i + 1 < n && isDigit(text.v(i + 1))) {
            let start = i
            if v == 48 && i + 1 < n && (text.v(i + 1) == 120 || text.v(i + 1) == 88) {
                i += 2
                while i < n && (isHex(text.v(i)) || text.v(i) == 95) { i += 1 }
            } else if v == 48 && i + 1 < n && (text.v(i + 1) == 98 || text.v(i + 1) == 66) {
                i += 2
                while i < n && (text.v(i) == 48 || text.v(i) == 49 || text.v(i) == 95) { i += 1 }
            } else if v == 48 && i + 1 < n && (text.v(i + 1) == 111 || text.v(i + 1) == 79) {
                i += 2
                while i < n && ((text.v(i) >= 48 && text.v(i) <= 55) || text.v(i) == 95) { i += 1 }
            } else {
                while i < n && (isDigit(text.v(i)) || text.v(i) == 95) { i += 1 }
                if i < n, text.v(i) == 46, i + 1 < n, isDigit(text.v(i + 1)) {
                    i += 1
                    while i < n && (isDigit(text.v(i)) || text.v(i) == 95) { i += 1 }
                }
                if i < n, text.v(i) == 101 || text.v(i) == 69 {
                    let mark = i
                    i += 1
                    if i < n, text.v(i) == 43 || text.v(i) == 45 { i += 1 }
                    if i < n, isDigit(text.v(i)) {
                        while i < n && isDigit(text.v(i)) { i += 1 }
                    } else {
                        i = mark
                    }
                }
            }
            if i < n, text.v(i) == 106 || text.v(i) == 74 { i += 1 }
            sink.add(start, i, .number, text)
            continue
        }
        if isWordStart(v) && v < 128 {
            let start = i
            while i < n && isWordContinue(text.v(i)) && text.v(i) < 128 { i += 1 }
            let word = String(String.UnicodeScalarView(text.scalars[start..<i]))
            if pythonLiterals.contains(word) {
                sink.add(start, i, .literal, text)
            } else if pythonKeywords.contains(word) {
                sink.add(start, i, .keyword, text)
            }
            continue
        }
        if v == 40 || v == 41 || v == 91 || v == 93 || v == 123 || v == 125 || v == 58 ||
            v == 44 || v == 46 || v == 59 || v == 61 || v == 43 || v == 45 || v == 42 ||
            v == 47 || v == 37 || v == 60 || v == 62 || v == 33 || v == 38 || v == 124 ||
            v == 94 || v == 126 {
            sink.add(i, i + 1, .punctuation, text)
        }
        i += 1
    }
}
