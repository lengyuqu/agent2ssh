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

/// Interface theme, also used by the terminal when it matches the app.
enum AppearanceTheme: String, Codable, CaseIterable, Identifiable, Sendable {
    case system, light, dark
    case midnightOps = "midnight-ops", dracula, nord, solarizedLight = "solarized-light"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: L("跟随系统")
        case .light: L("浅色")
        case .dark: L("深色")
        case .midnightOps: L("午夜指挥舱")
        case .dracula: L("Dracula")
        case .nord: L("Nord")
        case .solarizedLight: L("Solarized 浅色")
        }
    }
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light, .solarizedLight: NSAppearance(named: .aqua)
        case .dark, .midnightOps, .dracula, .nord: NSAppearance(named: .darkAqua)
        }
    }
}

/// Terminal color palette choice, including automatic and fixed palettes.
enum TerminalPaletteChoice: String, Codable, CaseIterable, Identifiable, Sendable {
    case system, app, dark, light, highContrast = "high-contrast"

    case githubDark = "github-dark", tokyoNight = "tokyo-night", dracula, nord
    case solarizedLight = "solarized-light", amber

    var id: String { rawValue }
    var title: String {
        switch self {
        case .githubDark: "GitHub Dark"
        case .tokyoNight: "Tokyo Night"
        case .dracula: "Dracula"
        case .nord: "Nord"
        case .solarizedLight: "Solarized Light"
        case .amber: "Amber"
        case .system: L("跟随系统")
        case .app: L("跟随应用")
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

    let ansi: [UInt32]

    static func == (lhs: TerminalPalette, rhs: TerminalPalette) -> Bool {
        lhs.background == rhs.background && lhs.foreground == rhs.foreground
            && lhs.cursor == rhs.cursor && lhs.selectionBackground == rhs.selectionBackground
            && lhs.selectionForeground == rhs.selectionForeground && lhs.ansi == rhs.ansi
    }

    /// Resolves `.system` from the current macOS appearance. The built-in schemes
    /// stay readable in both light and dark windows: dark uses a deep neutral
    /// background and bright text; light uses a near-white background and dark
    /// text; high contrast uses pure black/white with a strong cursor and
    /// selection.
    static func resolve(_ choice: TerminalPaletteChoice, systemIsDark: Bool,
                        appTheme: AppearanceTheme = .system) -> TerminalPalette {
        switch choice {
        case .githubDark: return .githubDark
        case .tokyoNight: return .tokyoNight
        case .dracula: return .dracula
        case .nord: return .nord
        case .solarizedLight: return .solarizedLight
        case .amber: return .amber
        case .system:
            return systemIsDark ? .dark : .light
        case .app:
            switch appTheme {
            case .system: return systemIsDark ? .githubDark : .solarizedLight
            case .dark: return .githubDark
            case .light, .solarizedLight: return .solarizedLight
            case .midnightOps: return .midnightOps
            case .dracula: return .dracula
            case .nord: return .nord
            }
        case .dark:
            return .dark
        case .light:
            return .light
        case .highContrast:
            return systemIsDark ? .highContrastDark : .highContrastLight
        }
    }

    typealias RGB = (r: UInt8, g: UInt8, b: UInt8)

    static func rgb(_ hex: UInt32) -> RGB {
        (UInt8(truncatingIfNeeded: hex >> 16), UInt8(truncatingIfNeeded: hex >> 8),
         UInt8(truncatingIfNeeded: hex))
    }

    private init(background: UInt32, foreground: UInt32, cursor: UInt32,
                 selectionBackground: UInt32, selectionForeground: UInt32, ansi: [UInt32] = []) {
        self.background = Self.rgb(background)
        self.foreground = Self.rgb(foreground)
        self.cursor = Self.rgb(cursor)
        self.selectionBackground = Self.rgb(selectionBackground)
        self.selectionForeground = Self.rgb(selectionForeground)
        self.ansi = ansi
    }

    static let dark = TerminalPalette(
        background: 0x0e1115, foreground: 0xe0e6f0, cursor: 0x6ec8ff,
        selectionBackground: 0x2e5c8c, selectionForeground: 0xffffff)
    static let light = TerminalPalette(
        background: 0xf8f9fa, foreground: 0x1c2026, cursor: 0x145caa,
        selectionBackground: 0xb4d2f5, selectionForeground: 0x0c1016)
    static let highContrastDark = TerminalPalette(
        background: 0x000000, foreground: 0xffffff, cursor: 0xffe600,
        selectionBackground: 0xffe600, selectionForeground: 0x000000)
    static let highContrastLight = TerminalPalette(
        background: 0xffffff, foreground: 0x000000, cursor: 0x00008c,
        selectionBackground: 0x00288c, selectionForeground: 0xffffff)

    // Match the named desktop presets in src/terminalThemes.ts, in SGR order.
    static let midnightOps = TerminalPalette(
        background: 0x0a0f18, foreground: 0xe6edf3, cursor: 0x2dd4bf,
        selectionBackground: 0x1a2334, selectionForeground: 0xe6edf3,
        ansi: [
            0x1c2637, 0xf25555, 0x34d399, 0xffb224, 0x58a6ff, 0xbc8cff, 0x2dd4bf, 0xe6edf3,
            0x33405a, 0xff7b72, 0x6ee7b7, 0xffd37a, 0x79c0ff, 0xd2a8ff, 0x4ae0cd, 0xffffff
        ])

    static let githubDark = TerminalPalette(
        background: 0x0d1117, foreground: 0xc9d1d9, cursor: 0x58a6ff,
        selectionBackground: 0x264f78, selectionForeground: 0xffffff,
        ansi: [
            0x484f58, 0xff7b72, 0x3fb950, 0xd29922, 0x58a6ff, 0xbc8cff, 0x39c5cf, 0xb1bac4,
            0x6e7681, 0xffa198, 0x56d364, 0xe3b341, 0x79c0ff, 0xd2a8ff, 0x56d4dd, 0xf0f6fc
        ])

    static let tokyoNight = TerminalPalette(
        background: 0x1a1b26, foreground: 0xc0caf5, cursor: 0xc0caf5,
        selectionBackground: 0x33467c, selectionForeground: 0xffffff,
        ansi: [
            0x15161e, 0xf7768e, 0x9ece6a, 0xe0af68, 0x7aa2f7, 0xbb9af7, 0x7dcfff, 0xa9b1d6,
            0x414868, 0xff899d, 0x9fe044, 0xfaba4a, 0x8db0ff, 0xc7a9ff, 0xa4daff, 0xc0caf5
        ])

    static let dracula = TerminalPalette(
        background: 0x282a36, foreground: 0xf8f8f2, cursor: 0xf8f8f2,
        selectionBackground: 0x44475a, selectionForeground: 0xffffff,
        ansi: [
            0x21222c, 0xff5555, 0x50fa7b, 0xf1fa8c, 0x8be9fd, 0xff79c6, 0x8be9fd, 0xf8f8f2,
            0x6272a4, 0xff6e6e, 0x69ff94, 0xffffa5, 0xd6acff, 0xff92df, 0xa4ffff, 0xffffff
        ])

    static let nord = TerminalPalette(
        background: 0x2e3440, foreground: 0xd8dee9, cursor: 0x88c0d0,
        selectionBackground: 0x4c566a, selectionForeground: 0xeceff4,
        ansi: [
            0x3b4252, 0xbf616a, 0xa3be8c, 0xebcb8b, 0x81a1c1, 0xb48ead, 0x88c0d0, 0xe5e9f0,
            0x4c566a, 0xd06f79, 0xb1d196, 0xf0d399, 0x8fbcbb, 0xc895bf, 0x8fbcbb, 0xeceff4
        ])

    static let solarizedLight = TerminalPalette(
        background: 0xfdf6e3, foreground: 0x586e75, cursor: 0x268bd2,
        selectionBackground: 0xd7e8ed, selectionForeground: 0x073642,
        ansi: [
            0x073642, 0xdc322f, 0x859900, 0xb58900, 0x268bd2, 0xd33682, 0x2aa198, 0xeee8d5,
            0x002b36, 0xcb4b16, 0x586e75, 0x657b83, 0x839496, 0x6c71c4, 0x93a1a1, 0xfdf6e3
        ])

    static let amber = TerminalPalette(
        background: 0x15110b, foreground: 0xffd7a3, cursor: 0xffb86c,
        selectionBackground: 0x5f3d1f, selectionForeground: 0xfff4df,
        ansi: [
            0x22180f, 0xff6b5f, 0x8bd66b, 0xf6c177, 0x7fb4ca, 0xd98fd9, 0x72d6c9, 0xffd7a3,
            0x7a5b3a, 0xff8b7f, 0xa6e989, 0xffd08a, 0x9ccfd8, 0xe8a2e8, 0x92eadf, 0xfff4df
        ])
}

enum AppearanceLimits {
    static let fontSizes = 11...32
    static let defaultFontSize = 13
    static func clampFontSize(_ value: Int) -> Int {
        min(fontSizes.upperBound, max(fontSizes.lowerBound, value))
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
    var terminalFontID: String?

    static let fresh = AppearanceDocument(
        version: currentVersion, language: .system, theme: .system,
        terminalPalette: .system, terminalFontSize: AppearanceLimits.defaultFontSize)

    private enum CodingKeys: String, CodingKey {
        case version, language, theme, terminalPalette, terminalFontSize, terminalFontID
    }

    init(version: Int, language: AppearanceLanguage, theme: AppearanceTheme,
         terminalPalette: TerminalPaletteChoice, terminalFontSize: Int, terminalFontID: String? = nil) {
        self.version = version
        self.language = language
        self.theme = theme
        self.terminalPalette = terminalPalette
        self.terminalFontSize = terminalFontSize
        self.terminalFontID = terminalFontID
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
        if let id = try? container.decode(String.self, forKey: .terminalFontID),
           !id.isEmpty, id.utf8.count <= 255, !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            terminalFontID = id
        }
    }
}

@MainActor
protocol AppearanceStorage: AnyObject {
    func read() -> Data?
    func write(_ data: Data) throws
}

@MainActor
final class UserDefaultsAppearanceStorage: AppearanceStorage {
    // Keep the original domain for the shipped app. A separately identified
    // bundle (e.g. a fixture) must never share the installed app's settings.
    static let suiteName: String = {
        guard let id = Bundle.main.bundleIdentifier, id != "org.agent2ssh.native-poc" else {
            return "Agent2SSHNative.appearance"
        }
        return id + ".appearance"
    }()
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
    /// Posted after any language, theme, palette, font or font-size change. SwiftUI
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
    private(set) var terminalFontID: String?
    private(set) var state: AppearancePersistenceState = .saved

    @ObservationIgnored private let storage: any AppearanceStorage
    @ObservationIgnored private let publishesSnapshot: Bool
    @ObservationIgnored private var appearanceObservation: NSKeyValueObservation?

    deinit {
        appearanceObservation?.invalidate()
        DistributedNotificationCenter.default().removeObserver(self)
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
        terminalFontID = loaded.terminalFontID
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

    func setTerminalFontID(_ next: String?) {
        guard terminalFontID != next else { return }
        terminalFontID = next
        commit()
    }

    func terminalMetrics(scale: CGFloat = 1) -> TerminalMetrics {
        TerminalMetrics(size: terminalFontSize, fontID: terminalFontID, scale: scale)
    }

    /// Out-of-range sizes are clamped; the stored document only ever holds
    /// the supported range. Returns the value actually kept.
    @discardableResult
    func setTerminalFontSize(_ next: Int) -> Int {
        let clamped = AppearanceLimits.clampFontSize(next)
        guard terminalFontSize != clamped else { return clamped }
        terminalFontSize = clamped
        commit()
        return clamped
    }

    func applyTerminalZoom(_ action: TerminalZoomAction) {
        switch action {
        case .increase: setTerminalFontSize(terminalFontSize + 1)
        case .decrease: setTerminalFontSize(terminalFontSize - 1)
        case .reset: setTerminalFontSize(AppearanceLimits.defaultFontSize)
        }
    }

    func restoreDefaults() {
        language = .system
        theme = .system
        terminalPalette = .system
        terminalFontSize = AppearanceLimits.defaultFontSize
        terminalFontID = nil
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
        // A forced interface appearance masks the system change in NSApp.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(systemThemeChanged),
            name: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil)
        appearanceObservation = app.observe(\.effectiveAppearance, options: [.old, .new]) { [weak self] _, change in
            let oldName = change.oldValue?.bestMatch(from: [.darkAqua, .aqua])
            let newName = change.newValue?.bestMatch(from: [.darkAqua, .aqua])
            guard oldName != newName else { return }
            Task { @MainActor [weak self] in
                self?.handleSystemAppearanceChange()
            }
        }
    }

    @objc private func systemThemeChanged() {
        if theme != .system { handleSystemAppearanceChange() }
    }

    func handleSystemAppearanceChange() {
        guard terminalPalette == .system || terminalPalette == .highContrast
                || (terminalPalette == .app && theme == .system) else { return }
        NotificationCenter.default.post(name: .appearancePreferencesChanged, object: self)
    }

    func palette(systemIsDark: Bool? = nil) -> TerminalPalette {
        let dark: Bool
        if let systemIsDark {
            dark = systemIsDark
        } else if theme != .system {
            dark = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
        } else {
            let match = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
            dark = match == .darkAqua
        }
        return TerminalPalette.resolve(terminalPalette, systemIsDark: dark, appTheme: theme)
    }

    private func commit() {
        let document = AppearanceDocument(
            version: AppearanceDocument.currentVersion, language: language, theme: theme,
            terminalPalette: terminalPalette, terminalFontSize: terminalFontSize, terminalFontID: terminalFontID)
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
