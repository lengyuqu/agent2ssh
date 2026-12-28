import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
struct LifecycleTests {
    @Test func preferencesSurviveColdStartAndStayWithinProfile() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = LifecyclePreferences(directory: root)
        #expect(!first.keepRunning)
        #expect(first.showStatusItem)
        first.keepRunning = true
        first.showStatusItem = false
        let reopened = LifecyclePreferences(directory: root)
        #expect(reopened.keepRunning && !reopened.showStatusItem)
        let other = LifecyclePreferences(directory: root.appending(path: "other"))
        #expect(!other.keepRunning && other.showStatusItem)
        #expect(SettingsView.isSectionAvailable(.lifecycle, for: Workspace()))
    }

    @Test func failedSaveDoesNotChangeClosingBehavior() {
        let prefs = LifecyclePreferences(directory: nil)
        prefs.keepRunning = true
        #expect(!prefs.keepRunning && prefs.saveError != nil)
    }

    @Test func onlySameProfileIsADuplicate() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let other = root.appending(path: "other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let owner = ProfileInstance(directory: root) {}
        let duplicate = ProfileInstance(directory: root) {}
        let independent = ProfileInstance(directory: other) {}
        #expect(!owner.isDuplicate && duplicate.isDuplicate && !independent.isDuplicate)
        withExtendedLifetime(owner) {}
    }

    @Test func simulatedEditorVetoesUpdateAndPreservesWork() {
        let exit = ExitProtection()
        let tabs = TerminalTabs()
        let active = tabs.insert(Host(name: "poc", host: "127.0.0.1"))
        let draft = "草稿"
        var responses: [Bool] = []
        var prompts = 0
        exit.requestUpdate({ responses.append($0) }) {
            let reply = exit.confirm {
                prompts += 1
                return draft.isEmpty
            }
            #expect(reply == .terminateCancel)
        }
        #expect(prompts == 1 && responses == [false])
        #expect(tabs.current === active && !active.isClosed && !exit.busy)
        #expect(exit.confirm { false } == .terminateCancel)
        #expect(responses == [false])
    }

    @Test func nestedQuitAndUpdateCannotRepeatPromptOrCleanup() {
        let exit = ExitProtection()
        var events: [String] = []
        exit.requestUpdate({ events.append("install: \($0)") }) {
            let reply = exit.confirm {
                events.append("prompt")
                #expect(exit.confirm { false } == .terminateCancel)
                exit.requestUpdate({ events.append("duplicate: \($0)") }) {
                    events.append("unexpected request")
                }
                return true
            }
            #expect(reply == .terminateNow)
        }
        #expect(exit.confirm { false } == .terminateNow)
        #expect(events == ["prompt", "duplicate: false"])
        exit.finish { events.append("stop") }
        exit.finish { events.append("unexpected stop") }
        #expect(events == ["prompt", "duplicate: false", "stop", "install: true"])
    }

    @Test func aLaterCancellationLeavesEarlierDiscardUnapplied() {
        let first = Workspace()
        let second = Workspace()
        var applications = 0
        let accepted = TerminalClosePrompt.confirmQuit([first, second], decide: { source in
            source === first ? .discard : nil
        }, apply: { _, _ in
            applications += 1
            return true
        })
        #expect(!accepted)
        #expect(applications == 0)
    }

    @Test func aFailedKeepLeavesOtherServiceDraftsUndiscarded() {
        let first = Workspace()
        let second = Workspace()
        var actions: [TerminalClosePrompt.DraftDecision] = []
        let accepted = TerminalClosePrompt.confirmQuit([first, second], decide: { source in
            source === first ? .discard : .keep
        }, apply: { decision, source in
            actions.append(decision)
            return source === first
        })
        #expect(!accepted)
        #expect(actions == [.keep])
    }

    @Test func closingChildDoesNotTerminateApplication() {
        let lifecycle = AppLifecycle()
        #expect(!lifecycle.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
    }
}
