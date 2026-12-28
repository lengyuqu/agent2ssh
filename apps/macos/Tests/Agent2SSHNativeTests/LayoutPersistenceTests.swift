import Foundation
import Testing
@testable import Agent2SSHNative

/// U15 through the real store, not the in-memory double: a throwaway
/// `UserDefaults` suite proves the production path round-trips and that a
/// second process would read the same document back.
@MainActor
@Test func u15TheRealUserDefaultsStoreSurvivesAFreshInstance() throws {
    let suite = "org.agent2ssh.native.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let first = LayoutPreferences(defaults: defaults)
    first.select(.compact)
    first.set(.headers, shown: false)
    first.setWidth(301)
    first.setHeight(0.52)
    first.setFoldedGroups(["prod"])
    first.setEdgePreview(false)
    #expect(first.state == .saved)

    // A new instance reads the same suite, exactly as a relaunch would.
    let second = LayoutPreferences(defaults: defaults)
    #expect(second.mode == .compact)
    #expect(second.shown(.headers) == false)
    #expect(second.shown(.tabs))
    #expect(second.profile.width == 301)
    #expect(second.profile.height == 0.52)
    #expect(second.profile.foldedGroups == ["prod"])
    #expect(second.profile.edgePreview == false)
    // The untouched modes are still their defaults.
    second.select(.standard)
    #expect(second.profile.width == 246)
    #expect(second.profile.foldedGroups.isEmpty)
}

@MainActor
@Test func u15AFocusExitSurvivesRelaunchInFocus() throws {
    let suite = "org.agent2ssh.native.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let first = LayoutPreferences(defaults: defaults)
    first.select(.compact)
    first.select(.focus)
    #expect(first.state == .saved)

    // Cold start in focus: "退出专注" must still return to compact.
    let second = LayoutPreferences(defaults: defaults)
    #expect(second.mode == .focus)
    second.leaveFocus()
    #expect(second.mode == .compact)
}

@MainActor
@Test func u15TheStoredDocumentIsLayoutOnlyAndBounded() throws {
    let suite = "org.agent2ssh.native.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let prefs = LayoutPreferences(defaults: defaults)
    prefs.setWidth(10_000)
    prefs.setHeight(5)
    let data = try #require(defaults.data(forKey: "layout"))
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    // Clamped, and no business content anywhere in the document.
    let profiles = try #require(object["profiles"] as? [String: Any])
    let standard = try #require(profiles["standard"] as? [String: Any])
    #expect((standard["width"] as? Double) == 320)
    #expect(abs((try #require(standard["height"] as? Double)) - 0.60) < 0.0001)
    let text = String(decoding: data, as: UTF8.self)
    #expect(!text.contains("@"), "偏好中不应出现用户名或地址")
    #expect(!text.contains("/"), "偏好中不应出现文件路径")
}

@MainActor @Test func macFix02CorruptUserDefaultsMarksRecovered() throws {
    let suite = "Agent2SSHNative.test.recovered.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(Data("{bad".utf8), forKey: "layout")
    let prefs = LayoutPreferences(defaults: defaults)
    #expect(prefs.mode == .standard)
    #expect(prefs.state == .recovered)
}

@MainActor @Test func previousLayoutRetainsOpenFilesAndApprovalsAcrossFocusAndRelaunch() {
    let old = """
        {"version":0,"mode":"focus","back":"compact","profiles":{
          "standard":{"shown":{"side":false,"files":true,"review":true,"queue":false},"width":288},
          "compact":{"shown":{"side":true,"review":true},"width":214},
          "focus":{"shown":{"files":true}}
        }}
        """
    let bytes = Data(old.utf8)
    let storage = MemoryLayoutStorage(data: bytes)
    let first = LayoutPreferences(storage: storage)
    #expect(first.mode == .focus && first.shown(.files))
    #expect(storage.data == bytes)

    first.toggleFocus()
    #expect(first.mode == .compact && first.shown(.side) && first.shown(.review))
    #expect(!first.shown(.files))
    #expect(first.profile.width == 214)
    first.select(.standard)
    #expect(!first.shown(.side) && first.shown(.files) && first.shown(.review))
    #expect(!first.shown(.queue) && first.profile.width == 288)

    let relaunched = LayoutPreferences(storage: storage)
    #expect(relaunched.mode == .standard && relaunched.shown(.files) && relaunched.shown(.review))
    relaunched.select(.compact)
    relaunched.toggleFocus()
    #expect(relaunched.shown(.files))
    relaunched.toggleFocus()
    #expect(relaunched.mode == .compact && relaunched.shown(.review))
}
