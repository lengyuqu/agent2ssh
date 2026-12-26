import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

private func defaults(_ name: String = "appearance-test-\(UUID().uuidString)") -> UserDefaults {
    let suite = UserDefaults(suiteName: name)!
    suite.removePersistentDomain(forName: name)
    return suite
}

@Suite @MainActor
struct PM26AppearancePreferencesTests {
    @Test func defaultsAreReasonableAndIndependentFromLayout() throws {
        let store = defaults()
        let prefs = AppearancePreferences(defaults: store)
        #expect(prefs.language == .system)
        #expect(prefs.theme == .system)
        #expect(prefs.terminalPalette == .system)
        #expect(prefs.terminalFontSize == 13)
        #expect(prefs.state == .saved)
        #expect(store.data(forKey: "layout") == nil, "外观偏好不写入布局键")
    }

    @Test func changesPersistAcrossRelaunch() throws {
        let name = "appearance-test-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        defer { store.removePersistentDomain(forName: name) }
        let prefs = AppearancePreferences(defaults: store)
        prefs.setLanguage(.en)
        prefs.setTheme(.dark)
        prefs.setTerminalPalette(.highContrast)
        #expect(prefs.setTerminalFontSize(16) == 16)
        #expect(prefs.state == .saved)

        let reloaded = AppearancePreferences(defaults: store)
        #expect(reloaded.language == .en)
        #expect(reloaded.theme == .dark)
        #expect(reloaded.terminalPalette == .highContrast)
        #expect(reloaded.terminalFontSize == 16)
        #expect(reloaded.state == .saved)
        // The stored document is versioned JSON in its own key.
        let data = try #require(store.data(forKey: "appearance"))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["version"] as? Int == AppearanceDocument.currentVersion)
        #expect(json["terminalPalette"] as? String == "high-contrast")
    }

    @Test func outOfRangeFontSizesAreClamped() throws {
        let store = defaults()
        let prefs = AppearancePreferences(defaults: store)
        #expect(prefs.setTerminalFontSize(1) == 11)
        #expect(prefs.setTerminalFontSize(999) == 32)
        #expect(prefs.setTerminalFontSize(15) == 15)
        #expect(AppearanceLimits.clampFontSize(-5) == 11)
        // Hand-written document with an out-of-range size is clamped on read.
        let doc = """
        {"version":1,"language":"en","theme":"light","terminalPalette":"system","terminalFontSize":40}
        """
        store.set(Data(doc.utf8), forKey: "appearance")
        let reloaded = AppearancePreferences(defaults: store)
        #expect(reloaded.terminalFontSize == 32)
        #expect(reloaded.language == .en)
        #expect(reloaded.theme == .light)
    }

    @Test func unknownValuesAndCorruptDocumentFallBackSafely() throws {
        let store = defaults()
        let partial = """
        {"version":1,"language":"klingon","theme":"neon","terminalPalette":"sepia","terminalFontSize":14,"unknownField":true}
        """
        store.set(Data(partial.utf8), forKey: "appearance")
        let prefs = AppearancePreferences(defaults: store)
        #expect(prefs.language == .system)
        #expect(prefs.theme == .system)
        #expect(prefs.terminalPalette == .system)
        #expect(prefs.terminalFontSize == 14, "未知字段不应连累合法字段")
        #expect(prefs.state == .saved)

        store.set(Data("{not json".utf8), forKey: "appearance")
        let corrupt = AppearancePreferences(defaults: store)
        #expect(corrupt.language == .system)
        #expect(corrupt.terminalFontSize == 13)
        #expect(corrupt.state == .recovered)

        store.set(Data("{\"version\":99,\"language\":\"en\"}".utf8), forKey: "appearance")
        let future = AppearancePreferences(defaults: store)
        #expect(future.state == .recovered)
        #expect(future.language == .system)
    }

    @Test func restoreDefaultsResetsEverything() throws {
        let store = defaults()
        let prefs = AppearancePreferences(defaults: store)
        prefs.setLanguage(.en); prefs.setTheme(.dark); prefs.setTerminalPalette(.light)
        _ = prefs.setTerminalFontSize(15)
        prefs.restoreDefaults()
        #expect(prefs.language == .system)
        #expect(prefs.theme == .system)
        #expect(prefs.terminalPalette == .system)
        #expect(prefs.terminalFontSize == 13)
    }

    @Test func appearanceNeverTouchesLayoutPreferencesDocument() throws {
        let store = defaults()
        let layout = LayoutPreferences(defaults: store)
        layout.set(.side, shown: false)
        layout.setWidth(300)
        let layoutBefore = try #require(store.data(forKey: "layout"))
        let prefs = AppearancePreferences(defaults: store)
        prefs.setLanguage(.en)
        prefs.setTheme(.dark)
        prefs.setTerminalPalette(.highContrast)
        _ = prefs.setTerminalFontSize(16)
        prefs.setTerminalFontID("Menlo-Regular")
        let layoutAfter = try #require(store.data(forKey: "layout"))
        #expect(layoutBefore == layoutAfter, "外观变更不得改写布局偏好文件")
        let layoutJSON = try #require(try JSONSerialization.jsonObject(with: layoutAfter) as? [String: Any])
        #expect(Set(layoutJSON.keys) == ["version", "mode", "back", "profiles"])
        let appearanceJSON = try #require(try JSONSerialization.jsonObject(with: store.data(forKey: "appearance")!) as? [String: Any])
        #expect(appearanceJSON["mode"] == nil)
        #expect(appearanceJSON["profiles"] == nil)
        // Layout still reads back unchanged.
        let reread = LayoutPreferences(defaults: store)
        #expect(reread.mode == layout.mode)
        #expect(reread.shown(.side) == false)
        #expect(reread.profile.width == 300)
    }

    @Test func changeNotificationAndApplicationAppearance() throws {
        let application = NSApplication.shared
        let originalAppearance = application.appearance
        defer { application.appearance = originalAppearance }
        let prefs = AppearancePreferences(defaults: defaults())
        var changes = 0
        let token = NotificationCenter.default.addObserver(forName: .appearancePreferencesChanged,
                                                           object: nil, queue: .main) { _ in changes += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        prefs.setTheme(.dark)
        #expect(changes >= 1)
        #expect(NSApp?.appearance?.name == .darkAqua)
        prefs.setTheme(.light)
        #expect(NSApp?.appearance?.name == .aqua)
        prefs.setTheme(.system)
        #expect(NSApp?.appearance == nil)
    }

    @Test func isolatedPreferencesDoNotChangeTheSharedLanguageSnapshot() async throws {
        let expected = AppearancePreferences.shared.resolvedLanguage
        let prefs = AppearancePreferences(defaults: defaults())
        prefs.setLanguage(expected == .zhHans ? .en : .zhHans)
        #expect(prefs.resolvedLanguage != expected)
        let background = await Task.detached { Localization.shared.currentLanguage() }.value
        #expect(background == expected)
        #expect(AppearancePreferences.shared.resolvedLanguage == expected)
    }

    @Test func languageResolutionAndFallback() throws {
        #expect(AppearanceLanguage.zhHans.resolved == .zhHans)
        #expect(AppearanceLanguage.en.resolved == .en)
        let prefs = AppearancePreferences(defaults: defaults())
        prefs.setLanguage(.zhHans)
        #expect(prefs.resolvedLanguage == .zhHans)
        prefs.setLanguage(.en)
        #expect(prefs.resolvedLanguage == .en)
        // English lookup of a missing key falls back to the Chinese source.
        #expect(Localization.shared.text("__missing_key__", language: .en) == "__missing_key__")
        #expect(Localization.shared.text("设置", language: .zhHans) == "设置")
    }
}

@Suite @MainActor
struct PM26TerminalAppearanceTests {
    @Test func palettesResolveForAllChoices() throws {
        for choice in TerminalPaletteChoice.allCases {
            let light = TerminalPalette.resolve(choice, systemIsDark: false)
            let dark = TerminalPalette.resolve(choice, systemIsDark: true)
            for palette in [light, dark] {
                #expect(TerminalPalette.contrast(palette.backgroundNSColor, palette.foregroundNSColor) >= 4.5,
                        "\(choice) 默认前景背景对比不足")
                #expect(TerminalPalette.contrast(palette.selectionBackgroundNSColor, palette.selectionForegroundNSColor) >= 4.5)
            }
        }
        let high = TerminalPalette.resolve(.highContrast, systemIsDark: true)
        #expect(high == TerminalPalette.highContrastDark)
        #expect(high.foreground == (255, 255, 255))
        #expect(high.background == (0, 0, 0))
        #expect(TerminalPalette.resolve(.system, systemIsDark: true) == TerminalPalette.dark)
        #expect(TerminalPalette.resolve(.system, systemIsDark: false) == TerminalPalette.light)
        #expect(TerminalPalette.resolve(.dark, systemIsDark: false) == TerminalPalette.dark)
        #expect(TerminalPalette.resolve(.light, systemIsDark: true) == TerminalPalette.light)
    }

    @Test func lowContrastExplicitColorsAreAdjustedButReadableColorsPreserved() throws {
        let dark = TerminalPalette.dark
        let bright = NSColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 1)
        #expect(dark.adjustedForeground(bright, against: dark.backgroundNSColor) == bright)
        let nearlyInvisible = NSColor(srgbRed: 0.07, green: 0.08, blue: 0.09, alpha: 1)
        let adjusted = dark.adjustedForeground(nearlyInvisible, against: dark.backgroundNSColor)
        #expect(TerminalPalette.contrast(adjusted, dark.backgroundNSColor) >= 3.0)
        let hc = TerminalPalette.highContrastLight
        let mid = NSColor(srgbRed: 0.6, green: 0.6, blue: 0.6, alpha: 1)
        let boosted = hc.adjustedForeground(mid, against: hc.backgroundNSColor)
        #expect(TerminalPalette.contrast(boosted, hc.backgroundNSColor) >= 7.0)
    }

    @Test func metricsScaleWithFontSizeAndClamp() throws {
        let base = TerminalMetrics(size: 13)
        #expect(base.cellWidth == 8)
        #expect(base.cellHeight == 18)
        #expect(base.regular.pointSize == 13)
        let large = TerminalMetrics(size: 16)
        #expect(large.cellWidth > base.cellWidth)
        #expect(large.cellHeight > base.cellHeight)
        #expect(large.regular.pointSize == 16)
        #expect(large.bold.pointSize == 16)
        let small = TerminalMetrics(size: 1)
        #expect(small.size == 11)
        #expect(small.cellWidth < base.cellWidth && small.cellHeight < base.cellHeight)
        #expect(TerminalMetrics(size: 99).size == 32)
        for size in AppearanceLimits.fontSizes {
            let m = TerminalMetrics(size: size)
            #expect(m.cellWidth >= small.cellWidth && m.cellHeight >= small.cellHeight)
            #expect(m.regular.pointSize == CGFloat(size))
        }
        // Bold and regular carry the same advance for grid stability.
        #expect(base.bold.pointSize == base.regular.pointSize)
    }

    @Test func terminalViewsReadPreferencesAndObserveChanges() throws {
        let terminal = try String(contentsOf: sourceURL("TerminalInputView.swift"), encoding: .utf8)
        #expect(terminal.contains("prefs.terminalMetrics(scale: scale)"))
        #expect(terminal.contains("prefs.palette()"))
        #expect(terminal.contains(".appearancePreferencesChanged"))
        #expect(terminal.contains("resizePTY(dimensions.0, dimensions.1)"))
        #expect(!terminal.contains("ofSize: 13"))
        let replay = try String(contentsOf: sourceURL("Views/RecordingPlayerWindow.swift"), encoding: .utf8)
        #expect(replay.contains("AppearancePreferences.shared.terminalMetrics("))
        #expect(replay.contains("AppearancePreferences.shared.palette()"))
        #expect(!replay.contains("ofSize: 13"))
        #expect(!replay.contains("resizePTY"), "回放不得通知远端 PTY")
    }

    @Test func appearanceSettingsSurfaceCoversAllControls() throws {
        let settings = try String(contentsOf: sourceURL("Views/AppearanceSettingsView.swift"), encoding: .utf8)
        for id in ["appearance-language", "appearance-theme", "appearance-font", "appearance-font-search", "appearance-font-size",
                   "appearance-terminal-palette", "appearance-reset", "appearance-palette-preview"] {
            #expect(settings.contains(id))
        }
        let app = try String(contentsOf: sourceURL("Agent2SSHNative.swift"), encoding: .utf8)
        #expect(app.contains("AppearanceSettingsView(workspace: workspace)"))
        #expect(app.contains("case .appearance:") && app.contains(".tag(section)"))
    }

    private func sourceURL(_ relative: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/Agent2SSHNative")
            .appending(path: relative)
    }
}

@Suite @MainActor
struct PM26LocalizationTests {
    private func table(_ language: ResolvedLanguage) throws -> [String: String] {
        let url = try #require(Localization.resourceURL(for: language), "缺少 \(language.rawValue) 资源")
        let entries = NSDictionary(contentsOf: url) as? [String: String]
        return try #require(entries, "无法解析 \(language.rawValue) Localizable.strings")
    }

    @Test func resourceTablesExistAndAreComplete() throws {
        let en = try table(.en)
        let zh = try table(.zhHans)
        #expect(en.count >= 2900, "英文字符串资源不足：\(en.count)")
        #expect(Set(en.keys) == Set(zh.keys), "中英文 key 集合必须一致")
        #expect(zh.allSatisfy { $0.key == $0.value }, "中文表以源文为键值")
        #expect(en["外观"] == "Appearance")
        #expect(en["设置"]?.isEmpty == false)
    }

    @Test func placeholdersMatchBetweenLanguages() throws {
        let en = try table(.en)
        let zh = try table(.zhHans)
        let pattern = try NSRegularExpression(pattern: #"%(\d+\$)?@"#)
        var mismatches: [String] = []
        for (key, value) in en {
            let keyPlaceholders = placeholders(key, regex: pattern)
            let valuePlaceholders = placeholders(value, regex: pattern)
            if keyPlaceholders.isEmpty && valuePlaceholders.isEmpty { continue }
            let keyIndices = sequentialIndices(keyPlaceholders)
            let valueIndices = sequentialIndices(valuePlaceholders)
            if valueIndices.sorted() != keyIndices.sorted() {
                mismatches.append(key)
            }
            #expect(zh[key] != nil, "中文表缺少键：\(key)")
        }
        #expect(mismatches.isEmpty, "占位符不一致：\(mismatches.prefix(5))")
    }

    @Test func englishTableContainsNoChineseResidue() throws {
        let en = try table(.en)
        let pattern = try NSRegularExpression(pattern: #"[\u4e00-\u9fff]"#)
        var suspects: [String] = []
        for (key, value) in en {
            let ns = value as NSString
            if pattern.firstMatch(in: value, range: NSRange(location: 0, length: ns.length)) != nil {
                suspects.append("\(key) => \(value)")
            }
        }
        #expect(suspects.isEmpty, "英文表残留中文：\(suspects.prefix(8))")
    }

    @Test func everySimpleSourceLiteralHasEnglishEntry() throws {
        let en = try table(.en)
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/Agent2SSHNative")
        let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        let regex = try NSRegularExpression(pattern: #"L\("((?:[^"\\]|\\.)*)"\)"#)
        var checked = 0
        var missing: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            if url.lastPathComponent == "Localization.swift" { continue }
            let source = try String(contentsOf: url, encoding: .utf8)
            let ns = source as NSString
            for match in regex.matches(in: source, range: NSRange(location: 0, length: ns.length)) {
                var key = ns.substring(with: match.range(at: 1))
                guard key.range(of: #"[\u4e00-\u9fff]"#, options: .regularExpression) != nil else { continue }
                // Interpolated templates are covered by the en/zh key-set equality test.
                if key.contains("\\(") { continue }
                key = key.replacingOccurrences(of: "\\\"", with: "\"")
                    .replacingOccurrences(of: "\\\\", with: "\\")
                    .replacingOccurrences(of: "\\n", with: "\n")
                checked += 1
                if en[key] == nil { missing.append("\(url.lastPathComponent): \(key)") }
            }
        }
        #expect(checked > 1500, "只扫描到 \(checked) 条静态 L(...) 文案")
        #expect(missing.isEmpty, "缺少英文翻译：\(missing.prefix(8))")
    }

    @Test func interpolationRenderingHandlesSequentialAndPositional() throws {
        #expect(Localization.substitute("Hello %@", arguments: ["world"]) == "Hello world")
        #expect(Localization.substitute("%2$@ of %1$@", arguments: ["10", "3"]) == "3 of 10")
        #expect(Localization.substitute("100%% %@", arguments: ["ok"]) == "100% ok")
        #expect(Localization.substitute("no args %@", arguments: []) == "no args %@")
        let value = LocalizedStringValue("已选 %@ 台", arguments: ["3"])
        #expect(Localization.shared.render(value, language: .zhHans) == "已选 3 台")
        #expect(Localization.shared.render(value, language: .en) != "已选 3 台")
        #expect(Localization.shared.render(value, language: .en).contains("3"))
    }

    private func placeholders(_ text: String, regex: NSRegularExpression) -> [String] {
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
            ns.substring(with: $0.range)
        }
    }
    private func sequentialIndices(_ items: [String]) -> [Int] {
        var next = 0
        return items.map { item in
            if item.hasPrefix("%") && item.contains("$") {
                return Int(item.dropFirst().dropLast(2)) ?? -1
            }
            next += 1
            return next
        }
    }
    private func reindex(_ items: [String]) -> [Int] {
        var next = 0
        return items.map { item in
            if item.hasPrefix("%") && item.contains("$") {
                return Int(item.dropFirst().dropLast(2)) ?? -1
            }
            next += 1
            return next
        }
    }
}

@MainActor @Suite struct PM26SystemAppearanceObservationTests {
    @Test func macFix07SystemAppearanceChangePostsOnlyForSystemDependentPalettes() {
        let storage = MemoryAppearanceStorage()
        let prefs = AppearancePreferences(storage: storage)
        var notifications = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .appearancePreferencesChanged, object: prefs, queue: .main) { _ in
                MainActor.assumeIsolated { notifications += 1 }
            }
        defer { NotificationCenter.default.removeObserver(observer) }

        // theme=.system, palette=.system -> posts.
        prefs.handleSystemAppearanceChange()
        #expect(notifications == 1)

        // theme=.system, palette=.highContrast -> posts.
        prefs.setTerminalPalette(.highContrast)
        notifications = 0
        prefs.handleSystemAppearanceChange()
        #expect(notifications == 1)

        // theme=.system, palette=.dark -> silent.
        prefs.setTerminalPalette(.dark)
        notifications = 0
        prefs.handleSystemAppearanceChange()
        #expect(notifications == 0)

        // A forced window theme must not mask a system-dependent terminal palette.
        prefs.setTheme(.dark)
        prefs.setTerminalPalette(.system)
        notifications = 0
        prefs.handleSystemAppearanceChange()
        #expect(notifications == 1)
    }
}

@MainActor private final class MemoryAppearanceStorage: AppearanceStorage {
    var data: Data?
    func read() -> Data? { data }
    func write(_ data: Data) { self.data = data }
}
