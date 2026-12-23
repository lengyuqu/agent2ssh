import Foundation

/// A Swift string literal captured with its interpolated values, so the lookup
/// key stays the source template (`"已选 %@ 台"`). SwiftUI/Swift's normal string
/// interpolation would collapse the template before a translation could see it.
struct LocalizedStringValue: ExpressibleByStringInterpolation, Equatable {
    struct StringInterpolation: StringInterpolationProtocol {
        var template = ""
        var arguments: [String] = []

        init(literalCapacity: Int, interpolationCount: Int) {
            template.reserveCapacity(literalCapacity + interpolationCount * 2)
            arguments.reserveCapacity(interpolationCount)
        }

        mutating func appendLiteral(_ literal: String) {
            template += literal
        }

        mutating func appendInterpolation<T>(_ value: T) {
            template += "%@"
            arguments.append(String(describing: value))
        }
    }

    let template: String
    let arguments: [String]

    init(_ template: String, arguments: [String] = []) {
        self.template = template
        self.arguments = arguments
    }

    init(stringLiteral value: String) {
        template = value
        arguments = []
    }

    init(stringInterpolation: StringInterpolation) {
        template = stringInterpolation.template
        arguments = stringInterpolation.arguments
    }
}

/// Runtime string lookup. Chinese is the source language (identity); English
/// comes from the bundled `en.lproj/Localizable.strings`. A missing English key
/// falls back to the Chinese source instead of showing a raw key.
final class Localization: @unchecked Sendable {
    static let shared = Localization()
    private let lock = NSLock()
    private var cache: [ResolvedLanguage: [String: String]] = [:]
    // Match the isolated test preferences even before the shared main-actor
    // preferences have been initialized by a view.
    private var snapshotLanguage: ResolvedLanguage =
        AppearancePreferences.isTestProcess ? .zhHans : AppearanceLanguage.system.resolved

    /// Called by the shared AppearancePreferences on every change. Keeps non-main calls
    /// (very rare: background formatting) consistent with the UI language.
    func setSnapshotLanguage(_ language: ResolvedLanguage) {
        lock.lock(); snapshotLanguage = language; lock.unlock()
    }

    func currentLanguage() -> ResolvedLanguage {
        if Thread.isMainThread {
            return MainActor.assumeIsolated { AppearancePreferences.shared.resolvedLanguage }
        }
        lock.lock(); defer { lock.unlock() }
        return snapshotLanguage
    }

    func text(_ key: String, language: ResolvedLanguage? = nil) -> String {
        let resolved = language ?? currentLanguage()
        guard resolved != .zhHans else { return key }
        return table(for: resolved)[key] ?? key
    }

    func render(_ value: LocalizedStringValue, language: ResolvedLanguage? = nil) -> String {
        let translated = text(value.template, language: language)
        return Self.substitute(translated, arguments: value.arguments)
    }

    /// Substitutes `%@` sequentially and `%n$@` positionally. `%%` is a literal
    /// percent. Unknown placeholders are left untouched.
    static func substitute(_ template: String, arguments: [String]) -> String {
        guard !arguments.isEmpty else { return template }
        var output = ""
        var next = 0
        var index = template.startIndex
        while index < template.endIndex {
            let char = template[index]
            if char == "%" {
                let after = template.index(after: index)
                if after < template.endIndex, template[after] == "%" {
                    output.append("%")
                    index = template.index(after: after)
                    continue
                }
                if after < template.endIndex, template[after] == "@" {
                    if next < arguments.count {
                        output += arguments[next]
                        next += 1
                    } else {
                        output += "%@"
                    }
                    index = template.index(after: after)
                    continue
                }
                var cursor = after
                var digits = ""
                while cursor < template.endIndex, template[cursor].isNumber, digits.count < 3 {
                    digits.append(template[cursor])
                    cursor = template.index(after: cursor)
                }
                if !digits.isEmpty, cursor < template.endIndex, template[cursor] == "$" {
                    let dollarNext = template.index(after: cursor)
                    if dollarNext < template.endIndex, template[dollarNext] == "@" {
                        if let position = Int(digits), position >= 1, position <= arguments.count {
                            output += arguments[position - 1]
                        } else {
                            output += "%\(digits)$@"
                        }
                        index = template.index(after: dollarNext)
                        continue
                    }
                }
            }
            output.append(char)
            index = template.index(after: index)
        }
        return output
    }

    /// English table from the package resource bundle. Missing resources (for
    /// example a development binary run outside the bundle) yield an empty
    /// table so every lookup falls back to the Chinese source.
    func table(for language: ResolvedLanguage) -> [String: String] {
        lock.lock()
        if let cached = cache[language] { lock.unlock(); return cached }
        lock.unlock()
        let loaded = Self.loadTable(language)
        lock.lock()
        cache[language] = loaded
        lock.unlock()
        return loaded
    }

    func reloadForTesting() {
        lock.lock(); cache.removeAll(); lock.unlock()
    }

    private static func loadTable(_ language: ResolvedLanguage) -> [String: String] {
        guard language != .zhHans else { return [:] }
        let bundle = Bundle.module
        let path = bundle.path(forResource: language.rawValue, ofType: "lproj")
            ?? bundle.path(forResource: language.rawValue, ofType: "lproj", inDirectory: "Resources")
        guard let path, let lproj = Bundle(path: path) else { return [:] }
        let url = lproj.url(forResource: "Localizable", withExtension: "strings")
            ?? URL(fileURLWithPath: path).appending(path: "Localizable.strings")
        guard let entries = NSDictionary(contentsOf: url) as? [String: String] else { return [:] }
        return entries
    }

    /// Resource paths for integrity tests (keys and placeholders).
    static func resourceURL(for language: ResolvedLanguage) -> URL? {
        let bundle = Bundle.module
        if let path = bundle.path(forResource: language.rawValue, ofType: "lproj") {
            let url = URL(fileURLWithPath: path).appending(path: "Localizable.strings")
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return bundle.url(forResource: "Localizable", withExtension: "strings",
                          subdirectory: language.rawValue + ".lproj")
    }
}

/// The single call site every localized literal goes through. The literal is
/// captured as a template; the current runtime language is read here so SwiftUI
/// views that call `L` are re-rendered automatically when the language changes.
func L(_ value: LocalizedStringValue) -> String {
    Localization.shared.render(value)
}
