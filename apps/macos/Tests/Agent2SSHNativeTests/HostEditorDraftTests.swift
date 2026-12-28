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
