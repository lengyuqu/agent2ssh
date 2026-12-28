import Testing
@testable import Agent2SSHNative

@Suite struct HostEditorDraftTests {
    @Test func blankAndRevertedCreateCanCloseWithoutConfirmation() {
        var draft = HostDraft(nil)
        #expect(!draft.valid)
        #expect(!draft.hasUnsavedChanges)
        #expect(HostEditorWriteState.editable.closeAction(for: draft) == .close)

        draft.profile.name = "lab"
        draft.profile.host = "127.0.0.1"
        draft.profile.user = "fixture"
        draft.port = "22"
        #expect(draft.valid)
        #expect(draft.hasUnsavedChanges)
        #expect(HostEditorWriteState.editable.closeAction(for: draft) == .confirmDiscard)

        draft.profile.name = ""
        draft.profile.host = ""
        draft.profile.user = nil
        draft.port = ""
        #expect(!draft.hasUnsavedChanges)
        #expect(HostEditorWriteState.editable.closeAction(for: draft) == .close)
    }

    @Test(arguments: ["", "0", "1", "65535", "65536", "22x", "-1", "+22", " 22", "999999999999999999999"])
    func hostPortDistinguishesDefaultFromInvalidInput(_ input: String) {
        var draft = HostDraft(nil)
        draft.profile.name = "lab"
        draft.profile.host = "127.0.0.1"
        draft.profile.user = "fixture"
        draft.port = input
        let expected: PortFieldValue = switch input {
        case "": .empty
        case "1": .valid(1)
        case "65535": .valid(65_535)
        case "0", "65536", "999999999999999999999": .outOfRange
        default: .invalidCharacters
        }
        #expect(draft.portValue == expected)
        #expect(draft.valid == (expected == .empty || expected.number != nil))
        #expect(draft.write.host.profile.port == expected.number)

        draft.port = "22"
        #expect(draft.valid)
        #expect(draft.write.host.profile.port == 22)
        #expect(draft.write.host.profile.user == "fixture")
        #expect(draft.write.host.profile.host == "127.0.0.1")
        #expect(draft.write.host.profile.name == "lab")
    }

    @Test func tunnelBindingAndTargetPortsUseDifferentDefaultsAndRanges() {
        let empty = TunnelPortFields(bind: "", target: " ")
        #expect(empty.binding == .empty)
        #expect(empty.bindingPort == 0)
        #expect(empty.target == .empty)
        let automatic = TunnelPortFields(bind: " 0 ", target: "0")
        #expect(automatic.binding == .valid(0))
        #expect(automatic.bindingPort == 0)
        #expect(automatic.target == .outOfRange)

        for port in [1, 65_535] {
            let value = TunnelPortFields(bind: String(port), target: String(port))
            #expect(value.bindingPort == port)
            #expect(value.target == .valid(port))
        }
        let invalidPorts: [(String, PortFieldValue)] = [
            ("65536", .outOfRange), ("80x", .invalidCharacters), ("-1", .invalidCharacters),
        ]
        for (input, expected) in invalidPorts {
            let invalid = TunnelPortFields(bind: input, target: input)
            #expect(invalid.binding == expected)
            #expect(invalid.bindingPort == nil)
            #expect(invalid.target == expected)
        }
    }

    @Test func invalidDraftStillNeedsConfirmation() {
        var draft = HostDraft(nil)
        draft.port = "2x"
        #expect(!draft.valid)
        #expect(draft.hasUnsavedChanges)
        #expect(HostEditorWriteState.editable.closeAction(for: draft) == .confirmDiscard)

        draft.port = ""
        draft.profile.name = "lab"
        #expect(!draft.valid)
        #expect(HostEditorWriteState.editable.closeAction(for: draft) == .confirmDiscard)
    }

    @Test func editTracksActualChangesAndIgnoresEquivalentFormValues() {
        let original = Host(name: "lab", host: "127.0.0.1", port: 22, env: "fixture")
        var draft = HostDraft(original)
        #expect(draft.valid)
        #expect(HostEditorWriteState.editable.closeAction(for: draft) == .close)

        draft.port = "022"
        draft.profile.tags = []
        draft.profile.group = "default"
        draft.profile.aiAllowed = true
        #expect(!draft.hasUnsavedChanges)

        draft.port = "0"
        #expect(!draft.valid)
        #expect(draft.hasUnsavedChanges)

        draft.port = "22"
        draft.profile.host = ""
        #expect(!draft.valid)
        #expect(draft.hasUnsavedChanges)

        draft.profile.host = original.host
        #expect(!draft.hasUnsavedChanges)
    }

    @Test func advancedAndCredentialEditsBothNeedConfirmation() {
        let original = Host(name: "lab", host: "127.0.0.1")
        var draft = HostDraft(original)
        draft.profile.initCommand = "pwd"
        #expect(draft.hasUnsavedChanges)
        draft.profile.initCommand = nil
        draft.profile.aiAllowed = false
        #expect(draft.hasUnsavedChanges)
        draft.profile.aiAllowed = true
        #expect(!draft.hasUnsavedChanges)

        draft.passwordChange = .replace
        #expect(!draft.valid)
        #expect(draft.hasUnsavedChanges)
        draft.password = "fixture-only"
        #expect(draft.valid)
        #expect(HostEditorWriteState.editable.closeAction(for: draft) == .confirmDiscard)

        draft.passwordChange = .keep
        #expect(!draft.hasUnsavedChanges)
        draft.passphraseChange = .clear
        #expect(HostEditorWriteState.editable.closeAction(for: draft) == .confirmDiscard)
    }

    @Test func writingBlocksCloseAndUnknownResultBlocksAnotherSave() {
        var draft = HostDraft(Host(name: "lab", host: "127.0.0.1"))
        draft.profile.env = "fixture"
        #expect(HostEditorWriteState.editable.allowsSave)
        #expect(!HostEditorWriteState.saving.allowsSave)
        #expect(HostEditorWriteState.saving.closeAction(for: draft) == .waitForWrite)
        #expect(HostEditorWriteState.saving.closeAction(for: HostDraft(nil)) == .waitForWrite)
        #expect(!HostEditorWriteState.resultUnknown.allowsSave)
        #expect(HostEditorWriteState.resultUnknown.closeAction(for: draft) == .close)
    }
}
