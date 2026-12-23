import AppKit
import Foundation
import Observation

/// Interface language. `.system` resolves from the OS preferred language at
/// render time, falling back to English when no supported language matches.
enum AppearanceLanguage: String, Codable, CaseIterable, Identifiable, Sendable {
    case system, zhHans = "zh-Hans", en

    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: L("跟随系统")
        case .zhHans: L("简体中文")
        case .en: "English"
        }
    }
    /// The concrete language used for strings.
    var resolved: ResolvedLanguage {
        switch self {
        case .zhHans: return .zhHans
        case .en: return .en
        case .system:
            let preferred = Locale.preferredLanguages.first?.lowercased() ?? ""
            return preferred.hasPrefix("zh") ? .zhHans : .en
        }
    }
}

enum ResolvedLanguage: String, Sendable {
    case zhHans = "zh-Hans"
    case en
}

/// Interface theme. The terminal's own color palette is chosen separately.
enum AppearanceTheme: String, Codable, CaseIterable, Identifiable, Sendable {
    case system, light, dark

    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: L("跟随系统")
        case .light: L("浅色")
        case .dark: L("深色")
        }
    }
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

/// Terminal color palette choice (F24). Independent from the interface theme.
enum TerminalPaletteChoice: String, Codable, CaseIterable, Identifiable, Sendable {
    case system, dark, light, highContrast = "high-contrast"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: L("跟随系统")
        case .dark: L("深色")
        case .light: L("浅色")
        case .highContrast: L("高对比")
        }
    }
}

/// Resolved palette used by both the live terminal and the recording replay.
/// Values are display-only: they never alter PTY bytes, selection text or
/// audit content.
struct TerminalPalette: Equatable, Sendable {
    let background: (r: UInt8, g: UInt8, b: UInt8)
    let foreground: (r: UInt8, g: UInt8, b: UInt8)
    let cursor: (r: UInt8, g: UInt8, b: UInt8)
    let selectionBackground: (r: UInt8, g: UInt8, b: UInt8)
    let selectionForeground: (r: UInt8, g: UInt8, b: UInt8)

    static func == (lhs: TerminalPalette, rhs: TerminalPalette) -> Bool {
        lhs.background == rhs.background && lhs.foreground == rhs.foreground
            && lhs.cursor == rhs.cursor && lhs.selectionBackground == rhs.selectionBackground
            && lhs.selectionForeground == rhs.selectionForeground
    }

    /// Resolves `.system` from the current macOS appearance. The four schemes
    /// stay readable in both light and dark windows: dark uses a deep neutral
    /// background and bright text; light uses a near-white background and dark
    /// text; high contrast uses pure black/white with a strong cursor and
    /// selection.
    static func resolve(_ choice: TerminalPaletteChoice, systemIsDark: Bool) -> TerminalPalette {
        switch choice {
        case .system:
            return systemIsDark ? .dark : .light
        case .dark:
            return .dark
        case .light:
            return .light
        case .highContrast:
            return systemIsDark ? .highContrastDark : .highContrastLight
        }
    }

    static let dark = TerminalPalette(
        background: (14, 17, 21), foreground: (224, 230, 240), cursor: (110, 200, 255),
        selectionBackground: (46, 92, 140), selectionForeground: (255, 255, 255))
    static let light = TerminalPalette(
        background: (248, 249, 250), foreground: (28, 32, 38), cursor: (20, 92, 170),
        selectionBackground: (180, 210, 245), selectionForeground: (12, 16, 22))
    static let highContrastDark = TerminalPalette(
        background: (0, 0, 0), foreground: (255, 255, 255), cursor: (255, 230, 0),
        selectionBackground: (255, 230, 0), selectionForeground: (0, 0, 0))
    static let highContrastLight = TerminalPalette(
        background: (255, 255, 255), foreground: (0, 0, 0), cursor: (0, 0, 140),
        selectionBackground: (0, 40, 140), selectionForeground: (255, 255, 255))
}

enum AppearanceLimits {
    static let fontSizes = [13, 14, 15, 16]
    static let defaultFontSize = 13
    static func clampFontSize(_ value: Int) -> Int {
        min(16, max(13, value))
    }
}

/// The persisted appearance document. Versioned and independent from layout
/// preferences: the layout document never gains language/theme/font fields.
struct AppearanceDocument: Codable, Equatable, Sendable {
    static let currentVersion = 1
    var version: Int
    var language: AppearanceLanguage
    var theme: AppearanceTheme
    var terminalPalette: TerminalPaletteChoice
    var terminalFontSize: Int

    static let fresh = AppearanceDocument(
        version: currentVersion, language: .system, theme: .system,
        terminalPalette: .system, terminalFontSize: AppearanceLimits.defaultFontSize)

    private enum CodingKeys: String, CodingKey {
        case version, language, theme, terminalPalette, terminalFontSize
    }

    init(version: Int, language: AppearanceLanguage, theme: AppearanceTheme,
         terminalPalette: TerminalPaletteChoice, terminalFontSize: Int) {
        self.version = version
        self.language = language
        self.theme = theme
        self.terminalPalette = terminalPalette
        self.terminalFontSize = terminalFontSize
    }

    /// Unknown enum values and out-of-range font sizes fall back individually,
    /// so one bad field never discards the rest of the document.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawVersion = (try? container.decode(Int.self, forKey: .version)) ?? 0
        version = rawVersion
        let rawLanguage = (try? container.decode(String.self, forKey: .language)) ?? ""
        language = AppearanceLanguage(rawValue: rawLanguage) ?? .system
        let rawTheme = (try? container.decode(String.self, forKey: .theme)) ?? ""
        theme = AppearanceTheme(rawValue: rawTheme) ?? .system
        let rawPalette = (try? container.decode(String.self, forKey: .terminalPalette)) ?? ""
        terminalPalette = TerminalPaletteChoice(rawValue: rawPalette) ?? .system
        let rawSize = (try? container.decode(Int.self, forKey: .terminalFontSize)) ?? AppearanceLimits.defaultFontSize
        terminalFontSize = AppearanceLimits.clampFontSize(rawSize)
    }
}

@MainActor
protocol AppearanceStorage: AnyObject {
    func read() -> Data?
    func write(_ data: Data) throws
}

@MainActor
final class UserDefaultsAppearanceStorage: AppearanceStorage {
    static let suiteName = "Agent2SSHNative.appearance"
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults? = UserDefaults(suiteName: suiteName), key: String = "appearance") {
        self.defaults = defaults ?? .standard
        self.key = key
    }

    func read() -> Data? { defaults.data(forKey: key) }

    func write(_ data: Data) throws {
        defaults.set(data, forKey: key)
        guard defaults.data(forKey: key) == data else {
            throw CocoaError(.fileWriteNoPermission,
                             userInfo: [NSLocalizedDescriptionKey: L("无法写入外观偏好。")])
        }
    }
}

enum AppearancePersistenceState: Equatable, Sendable {
    case saved
    case sessionOnly
    case recovered
}

extension Notification.Name {
    /// Posted after any language, theme, palette or font-size change. SwiftUI
    /// views observe `AppearancePreferences.shared` directly; AppKit views
    /// (terminal glyphs, window titles, menus) listen for this.
    static let appearancePreferencesChanged = Notification.Name("agent2ssh.appearance.changed")
}

@MainActor @Observable
final class AppearancePreferences {
    // SwiftPM may run live scenarios and renders in different processes
    // concurrently. Their temporary language and font choices must not be
    // published to the app's preferences suite or to another test process.
    nonisolated static let isTestProcess =
        Bundle(for: AppearancePreferences.self).bundleURL.pathExtension == "xctest"

    static let shared: AppearancePreferences = {
        if isTestProcess {
            // Source-language contract assertions are deterministic on Chinese
            // and English runners. Localization tests select English explicitly.
            return AppearancePreferences(storage: SessionStorage(),
                                         initialLanguage: .zhHans, publishesSnapshot: true)
        }
        return AppearancePreferences(publishesSnapshot: true)
    }()

    private final class SessionStorage: AppearanceStorage {
        private var data: Data?
        func read() -> Data? { data }
        func write(_ data: Data) { self.data = data }
    }

    private(set) var language: AppearanceLanguage
    private(set) var theme: AppearanceTheme
    private(set) var terminalPalette: TerminalPaletteChoice
    private(set) var terminalFontSize: Int
    private(set) var state: AppearancePersistenceState = .saved

    @ObservationIgnored private let storage: any AppearanceStorage
    @ObservationIgnored private let publishesSnapshot: Bool
    @ObservationIgnored private var appearanceObservation: NSKeyValueObservation?

    deinit {
        appearanceObservation?.invalidate()
    }

    init(storage: (any AppearanceStorage)? = nil,
         initialLanguage: AppearanceLanguage = .system,
         publishesSnapshot: Bool = false) {
        let store: any AppearanceStorage = storage ?? UserDefaultsAppearanceStorage()
        self.storage = store
        self.publishesSnapshot = publishesSnapshot
        var loaded = AppearanceDocument.fresh
        loaded.language = initialLanguage
        if let data = store.read() {
            if let document = try? JSONDecoder().decode(AppearanceDocument.self, from: data),
               document.version >= 1, document.version <= AppearanceDocument.currentVersion {
                loaded = document
                loaded.terminalFontSize = AppearanceLimits.clampFontSize(document.terminalFontSize)
            } else {
                loaded = .fresh
                state = .recovered
            }
        }
        language = loaded.language
        theme = loaded.theme
        terminalPalette = loaded.terminalPalette
        terminalFontSize = loaded.terminalFontSize
        if publishesSnapshot { Localization.shared.setSnapshotLanguage(loaded.language.resolved) }
    }

    /// Convenience for tests: inject a throwaway defaults suite.
    convenience init(defaults: UserDefaults, key: String = "appearance") {
        self.init(storage: UserDefaultsAppearanceStorage(defaults: defaults, key: key))
    }

    var resolvedLanguage: ResolvedLanguage { language.resolved }

    func setLanguage(_ next: AppearanceLanguage) {
        guard language != next else { return }
        language = next
        commit()
    }

    func setTheme(_ next: AppearanceTheme) {
        guard theme != next else { return }
        theme = next
        commit()
        applyToApplication()
    }

    func setTerminalPalette(_ next: TerminalPaletteChoice) {
        guard terminalPalette != next else { return }
        terminalPalette = next
        commit()
    }

    /// Out-of-range sizes are clamped; the stored document only ever holds
    /// 13...16. Returns the value actually kept.
    @discardableResult
    func setTerminalFontSize(_ next: Int) -> Int {
        let clamped = AppearanceLimits.clampFontSize(next)
        guard terminalFontSize != clamped else { return clamped }
        terminalFontSize = clamped
        commit()
        return clamped
    }

    func restoreDefaults() {
        language = .system
        theme = .system
        terminalPalette = .system
        terminalFontSize = AppearanceLimits.defaultFontSize
        commit()
        applyToApplication()
    }

    /// Applies the interface theme to AppKit so menus, popovers, panels and
    /// SwiftUI windows all change at once without restarting or touching any
    /// terminal session.
    func applyToApplication() {
        let appearance = theme.nsAppearance
        NSApp?.appearance = appearance
        for window in NSApp?.windows ?? [] {
            window.appearance = appearance
        }
        startObservingSystemAppearance()
    }

    func startObservingSystemAppearance() {
        guard appearanceObservation == nil, let app = NSApp else { return }
        appearanceObservation = app.observe(\.effectiveAppearance, options: [.old, .new]) { [weak self] _, change in
            let oldName = change.oldValue?.bestMatch(from: [.darkAqua, .aqua])
            let newName = change.newValue?.bestMatch(from: [.darkAqua, .aqua])
            guard oldName != newName else { return }
            Task { @MainActor [weak self] in
                self?.handleSystemAppearanceChange()
            }
        }
    }

    func handleSystemAppearanceChange() {
        guard theme == .system,
              terminalPalette == .system || terminalPalette == .highContrast else { return }
        NotificationCenter.default.post(name: .appearancePreferencesChanged, object: self)
    }

    func palette(systemIsDark: Bool? = nil) -> TerminalPalette {
        let dark: Bool
        if let systemIsDark {
            dark = systemIsDark
        } else {
            let match = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
            dark = match == .darkAqua
        }
        return TerminalPalette.resolve(terminalPalette, systemIsDark: dark)
    }

    private func commit() {
        let document = AppearanceDocument(
            version: AppearanceDocument.currentVersion, language: language, theme: theme,
            terminalPalette: terminalPalette, terminalFontSize: terminalFontSize)
        do {
            let data = try JSONEncoder().encode(document)
            try storage.write(data)
            state = .saved
        } catch {
            state = .sessionOnly
        }
        if publishesSnapshot { Localization.shared.setSnapshotLanguage(language.resolved) }
        NotificationCenter.default.post(name: .appearancePreferencesChanged, object: self)
    }
}
