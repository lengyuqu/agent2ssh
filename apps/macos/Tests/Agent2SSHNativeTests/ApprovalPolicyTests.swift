import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
struct ApprovalPolicyTests {
    private let target = ApprovalPolicyTarget(generation: UUID(), directory: "/tmp/synthetic", editorSupported: true)

    private func policy(_ name: String, origin: Int? = nil) -> ApprovalPolicyRule {
        ApprovalPolicyRule(origin: origin, policy: ApprovalPolicy(name: name))
    }

    private func snapshot(_ revision: String, _ rules: [ApprovalPolicyRule]) -> ApprovalPolicySnapshot {
        ApprovalPolicySnapshot(source: "policy.toml", revision: revision, rules: rules)
    }

    @Test func draftsKeepOriginsAndCancelDoesNotWrite() async throws {
        let input = snapshot([policy("first", origin: 0), policy("second", origin: 1)])
        let daemon = Fixture(input, target: target)
        let store = ApprovalPolicyStore()
        await store.reload(daemon.client)
        let first = try #require(store.rows.first)
        var updated = first.rule
        updated.enabled = false
        updated.policy.name = "renamed"
        store.update(updated, id: first.id)
        store.moveSelected(1)
        store.update(policy("added"), id: nil)
        #expect(store.rules.map(\.origin) == [1, 0, nil])
        store.makePlan(target)
        let pending = try #require(store.pending)
        #expect(pending.changes.count == 5)
        store.cancelPlan()
        await store.save(pending, using: daemon.client)
        #expect(daemon.writes == 0)
        #expect(store.dirty)
        #expect(daemon.snapshot == input)
    }

    @Test func saveUsesPreflightWriteAndReadback() async throws {
        let daemon = Fixture(snapshot([policy("first", origin: 0)]), target: target)
        let store = ApprovalPolicyStore()
        await store.reload(daemon.client)
        store.update(policy("second"), id: nil)
        store.makePlan(target)
        try await store.save(#require(store.pending), using: daemon.client)
        #expect(daemon.requests == ["read", "read", "write", "read"])
        #expect(store.status == .saved)
        #expect(!store.dirty)
        #expect(store.rules.map(\.origin) == [0, 1])
    }

    @Test func retainsDraftAndShowsActualConcurrentVersion() async throws {
        for duringWrite in [false, true] {
            let input = snapshot([policy("first", origin: 0)])
            let external = snapshot("v2", [policy("other writer", origin: 0)])
            let daemon = Fixture(input, target: target)
            let store = ApprovalPolicyStore()
            await store.reload(daemon.client)
            store.update(policy("new draft"), id: nil)
            store.makePlan(target)
            if duringWrite { daemon.competingWrite = external } else { daemon.snapshot = external }
            try await store.save(#require(store.pending), using: daemon.client)
            #expect(daemon.writes == (duringWrite ? 1 : 0))
            #expect(store.status == .conflict)
            #expect(store.external == external)
            #expect(store.rules.map(\.policy.name) == ["first", "new draft"])
            #expect(!store.canSave(target))
            await store.reload(daemon.client, discardingDraft: true)
            #expect(store.snapshot == external)
            #expect(!store.dirty)
        }
    }

    @Test func lostReplyReconcilesWithReadAndNeverReplaysWrite() async throws {
        let daemon = Fixture(snapshot([policy("first", origin: 0)]), target: target)
        let store = ApprovalPolicyStore()
        await store.reload(daemon.client)
        store.update(policy("draft"), id: nil)
        store.makePlan(target)
        daemon.dropReply = true
        daemon.readOfflineAfterWrite = true
        try await store.save(#require(store.pending), using: daemon.client)
        #expect(store.status == .unknown)
        #expect(store.dirty)
        #expect(!store.canSave(target))
        daemon.offline = false
        await store.reload(daemon.client)
        #expect(daemon.writes == 1)
        #expect(store.status == .currentMatches)
        #expect(!store.dirty)
        #expect(store.rules.map(\.policy.name) == ["first", "draft"])
    }

    @Test func sameVisibleFieldsDoNotConfirmReorderingAfterLostReply() async throws {
        let daemon = Fixture(snapshot([policy("equal", origin: 0), policy("equal", origin: 1)]), target: target)
        let store = ApprovalPolicyStore()
        await store.reload(daemon.client)
        store.moveSelected(1)
        daemon.dropBeforeWriting = true
        store.makePlan(target)
        try await store.save(#require(store.pending), using: daemon.client)
        #expect(store.status == .unchanged)
        #expect(store.dirty)
        #expect(store.rules.map(\.origin) == [1, 0])
        #expect(daemon.writes == 1)
    }

    @Test func openPolicyFormProtectsAppQuitBeforeApplyingToDraft() {
        let workspace = Workspace()
        let store = workspace.approvalPolicies
        #expect(!TerminalClosePrompt.summarize(workspace).needsConfirmation)
        store.editor = ApprovalPolicyEditorDraft(rule: policy("typed name"), rowID: nil, source: "policy.toml")
        #expect(!store.dirty)
        #expect(TerminalClosePrompt.summarize(workspace).approvalPolicyDraft)
        store.editor = nil
        #expect(!TerminalClosePrompt.summarize(workspace).needsConfirmation)
    }

    @Test func targetChangeInvalidatesPlanAndOlderDaemonStaysReadOnly() async throws {
        let input = snapshot([policy("first", origin: 0)])
        let daemon = Fixture(input, target: target)
        let store = ApprovalPolicyStore()
        await store.reload(daemon.client)
        store.update(policy("draft"), id: nil)
        store.makePlan(target)
        let plan = try #require(store.pending)
        daemon.current = false
        store.connectionChanged(nil)
        await store.save(plan, using: daemon.client)
        #expect(daemon.writes == 0)
        #expect(store.pending == nil)
        #expect(store.dirty)

        let restarted = ApprovalPolicyTarget(generation: UUID(), directory: target.directory, editorSupported: true)
        let restartedDaemon = Fixture(input, target: restarted)
        await store.reload(restartedDaemon.client)
        #expect(store.canSave(restarted))
        #expect(store.pending == nil)

        let older = ApprovalPolicyTarget(generation: UUID(), directory: "/tmp/older", editorSupported: false)
        let legacy = ApprovalPolicySnapshot(source: nil, revision: nil, rules: [policy("legacy")])
        let olderDaemon = Fixture(legacy, target: older)
        await store.reload(olderDaemon.client)
        #expect(!store.canEdit(older))
        #expect(store.rules.last?.policy.name == "draft")
        await store.reload(olderDaemon.client, discardingDraft: true)
        #expect(!store.canEdit(older))
        #expect(store.rules.map(\.policy.name) == ["legacy"])
    }

    @Test func editFormPreservesExactPatternAndParsesOptionalTTL() throws {
        let initial = policy("name", origin: 5)
        var form = ApprovalPolicyEditorDraft(rule: initial, rowID: nil, source: "policy.toml")
        form.hostText = "a mac\n SSHb "
        form.tagText = "prod\n\n ops"
        form.rule.policy.commandPattern = "echo * "
        form.ttlText = "0"
        #expect(form.validated() == nil)
        form.ttlText = " 45 "
        let changed = try #require(form.validated())
        #expect(changed.policy.hosts == ["a mac", "SSHb"])
        #expect(changed.policy.tags == ["prod", "ops"])
        #expect(changed.policy.commandPattern == "echo * ")
        #expect(changed.policy.ttlSecs == 45)
        #expect(changed.origin == initial.origin)
        form.ttlText = ""
        #expect(form.validated()?.policy.ttlSecs == nil)
    }

    @Test func paletteRoutesApprovalToolsToSeparateReviewTabs() {
        let commands = PaletteModel.mcpCommands(query: ">ssh_approval_policies_list")
            + PaletteModel.mcpCommands(query: ">ssh_approval_check")
        #expect(commands.first { $0.id == "mcp:ssh_approval_policies_list" }?.destination == .approvalReview(.policies))
        #expect(commands.first { $0.id == "mcp:ssh_approval_check" }?.destination == .approvalReview(.preview))
    }

    private func snapshot(_ rows: [ApprovalPolicyRule]) -> ApprovalPolicySnapshot { snapshot("v1", rows) }

    @MainActor
    private final class Fixture {
        var snapshot: ApprovalPolicySnapshot
        let target: ApprovalPolicyTarget
        var current = true
        var dropReply = false
        var dropBeforeWriting = false
        var offline = false
        var readOfflineAfterWrite = false
        var competingWrite: ApprovalPolicySnapshot?
        var writes = 0
        var requests: [String] = []

        init(_ initial: ApprovalPolicySnapshot, target: ApprovalPolicyTarget) {
            snapshot = initial
            self.target = target
        }

        var client: ApprovalPolicyClient {
            ApprovalPolicyClient(target: target, isCurrent: { self.current }, read: {
                self.requests.append("read")
                if self.offline { throw DaemonError(message: "fixture offline") }
                return self.snapshot
            }, write: { edit in
                self.writes += 1
                self.requests.append("write")
                if self.dropBeforeWriting {
                    throw DaemonError(message: "fixture dropped request", kind: .resultUnknown)
                }
                if let competingWrite = self.competingWrite {
                    self.snapshot = competingWrite
                    throw DaemonError(message: "fixture conflict", status: 409, kind: .response)
                }
                let rules = edit.rules.enumerated().map { index, row in
                    ApprovalPolicyRule(origin: index, enabled: row.enabled, policy: row.policy)
                }
                self.snapshot = ApprovalPolicySnapshot(source: self.snapshot.source, revision: "written", rules: rules)
                self.offline = self.readOfflineAfterWrite
                if self.dropReply {
                    throw DaemonError(message: "fixture dropped reply", kind: .resultUnknown)
                }
                return self.snapshot
            }, preview: { _ in
                throw DaemonError(message: "fixture preview unused")
            })
        }
    }
}
