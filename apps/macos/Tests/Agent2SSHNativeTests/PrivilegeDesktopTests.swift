import AppKit
import Foundation
import SwiftUI
import Testing
import UserNotifications
@testable import Agent2SSHNative

private struct PrivilegeFixtures: Decodable {
    struct Update: Decodable {
        let input: HostPrivilegeUpdate
        let action: HostPrivilegeUpdate.Action
    }
    let version: Int
    let legacyHost: Agent2SSHNative.Host
    let hostState: HostPrivilegeState
    let hostUpdates: [Update]
    let tasks: [String: PrivilegeTask]
    let desktopApproval: DesktopPrivilegeApproval
    let desktopPrompts: [String: DesktopPrivilegePrompt]
    let desktopReceipts: [DesktopPrivilegeReceipt]
    let capabilities: [String: [String]]

    enum CodingKeys: String, CodingKey {
        case version, tasks, capabilities
        case legacyHost = "legacy_host"
        case hostState = "host_state"
        case hostUpdates = "host_updates"
        case desktopApproval = "desktop_approval"
        case desktopPrompts = "desktop_prompts"
        case desktopReceipts = "desktop_receipts"
    }

    static func raw() throws -> Data {
        let here = URL(fileURLWithPath: #filePath)
        let root = (0..<5).reduce(here) { url, _ in url.deletingLastPathComponent() }
        return try Data(contentsOf: root.appending(path: "src-tauri/tests/fixtures/privilege-v1.json"))
    }

    static func load() throws -> Self { try decode(raw()) }

    static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Self.self, from: data)
    }

    func approvalRow() throws -> PrivilegeDesktopTask {
        try .init(task: #require(tasks["awaiting_approval"]), approval: desktopApproval)
    }

    // Adapt only the task/binding IDs and basis so separate frozen fixture
    // records exercise a single task's lifecycle in the mock.
    func waitingRow(_ kind: String, taskID: String? = nil, basis: PrivilegeTask.ApprovalBasis? = nil,
                    state: PrivilegeCredentialState? = .notConfigured) throws -> PrivilegeDesktopTask {
        let base = try #require(tasks["awaiting_su_password"])
        let prompt = try #require(desktopPrompts[kind])
        let originalBinding = prompt.binding
        let id = taskID ?? originalBinding.taskID
        let task = PrivilegeTask(taskID: id, status: base.status, phase: base.phase,
                                 approval: basis ?? base.approval, commandStarted: base.commandStarted,
                                 outcomeUnknown: base.outcomeUnknown, waitingUserUntil: base.waitingUserUntil,
                                 errorCode: base.errorCode, result: base.result)
        let binding = DesktopPrivilegePrompt.Binding(daemonInstanceID: originalBinding.daemonInstanceID,
                                                      taskID: id, promptID: originalBinding.promptID,
                                                      planID: id == desktopApproval.taskID
                                                          ? desktopApproval.planID : originalBinding.planID)
        let matchingPrompt = DesktopPrivilegePrompt(binding: binding, plan: prompt.plan, challenge: prompt.challenge,
                                                     expiresAt: prompt.expiresAt, saveTarget: prompt.saveTarget)
        return .init(task: task, prompt: matchingPrompt, savedCredential: state)
    }
}

@MainActor
private final class PrivilegeMock: SavedPrivilegeTaskAdapter, HostPrivilegeAdapter {
    struct SimulatedFailure: Error {}
    var rows: [PrivilegeDesktopTask] = []
    var nextRows: [PrivilegeDesktopTask]?
    var lastApproval: DesktopPrivilegeApproval?
    var lastDecision: ApprovalNotificationDecision?
    var hostStatesRead: [String] = []
    var answers: [DesktopPrivilegePrompt.Binding] = []
    var savedAnswers: [DesktopPrivilegePrompt.Binding] = []
    var saveTargets: [DesktopPrivilegePrompt.SaveTarget?] = []
    var replacements: [Bool] = []
    var cancelled: [DesktopPrivilegePrompt.Binding] = []
    var shouldDropReply = false
    var failedRead = false
    var reads = 0
    var receipt = DesktopPrivilegeReceipt.received
    var answerInFlight: (@MainActor () async -> Void)?
    let hostState: HostPrivilegeState

    init(_ fixtures: PrivilegeFixtures) { hostState = fixtures.hostState }

    func state(for host: Agent2SSHNative.Host, in scope: PrivilegeDesktopScope) async throws -> HostPrivilegeState {
        hostStatesRead.append(host.name)
        return hostState
    }

    func write(_ host: HostWrite, plan: HostPrivilegeWritePlan, replacement: HostPrivilegeReplacement?,
               in scope: PrivilegeDesktopScope) async throws(HostPrivilegeWriteIssue) {}

    func snapshot(in scope: PrivilegeDesktopScope) async throws -> [PrivilegeDesktopTask] {
        reads += 1
        if failedRead { throw SimulatedFailure() }
        return rows
    }

    func decide(_ approval: DesktopPrivilegeApproval, decision: ApprovalNotificationDecision,
                in scope: PrivilegeDesktopScope) async throws {
        lastApproval = approval
        lastDecision = decision
        if let nextRows { rows = nextRows }
    }

    func answer(_ answer: DesktopPrivilegeAnswer, for binding: DesktopPrivilegePrompt.Binding,
                in scope: PrivilegeDesktopScope) async throws -> DesktopPrivilegeReceipt {
        answers.append(binding)
        saveTargets.append(answer.saveTarget)
        replacements.append(answer.allowReplacement)
        await answerInFlight?()
        if let nextRows { rows = nextRows }
        if shouldDropReply { throw SimulatedFailure() }
        return receipt
    }

    func useSavedPassword(for binding: DesktopPrivilegePrompt.Binding,
                          in scope: PrivilegeDesktopScope) async throws -> DesktopPrivilegeReceipt {
        savedAnswers.append(binding)
        if shouldDropReply { throw SimulatedFailure() }
        return receipt
    }

    func cancel(_ binding: DesktopPrivilegePrompt.Binding, in scope: PrivilegeDesktopScope) async throws {
        cancelled.append(binding)
        if let nextRows { rows = nextRows }
    }
}

@Suite @MainActor
struct PrivilegeDesktopTests {
    private var scope: PrivilegeDesktopScope {
        .init(workspace: UUID(), revision: UUID(), daemonInstanceID: "daemon-fixture")
    }

    @Test func savedPasswordIntentUsesTheSamePromptAndNeverRetriesAfterLoss() async throws {
        let fixture = try PrivilegeFixtures.load()
        let mock = PrivilegeMock(fixture)
        var row = try fixture.waitingRow("sudo_password", state: .configured)
        let bindingScope = scope
        let prompt = try #require(row.prompt)
        let now = prompt.expiresAt.addingTimeInterval(-60)
        #expect(row.offerSavedPassword(for: prompt) == nil)
        row.savedChoice = .suPassword
        #expect(row.offerSavedPassword(for: prompt) == nil)
        row.savedChoice = .loginPassword
        #expect(row.offerSavedPassword(for: prompt) == .loginPassword)
        var otp = try fixture.waitingRow("one_time_code", state: .configured)
        otp.savedChoice = .loginPassword
        let otpPrompt = try #require(otp.prompt)
        #expect(otp.offerSavedPassword(for: otpPrompt) == nil)
        let model = PrivilegeDesktopModel()
        mock.rows = [row]
        _ = await model.refresh(in: bindingScope, adapter: mock, stillCurrent: { true })
        mock.shouldDropReply = true
        await model.useSavedPassword(for: prompt, now: now, in: bindingScope, adapter: mock, stillCurrent: { true })
        await model.useSavedPassword(for: prompt, now: now, in: bindingScope, adapter: mock, stillCurrent: { true })
        #expect(mock.savedAnswers == [prompt.binding])
        #expect(mock.answers.isEmpty)
        #expect(model.feedback(for: prompt) == .unknown)
        #expect(mock.reads >= 2)
    }

    @Test func hostWriteUsesIndependentCredentialActionsAndKeepsV1MaterialOutOfLegacyJSON() throws {
        let fixtures = try PrivilegeFixtures.load()
        #expect(fixtures.version == 1)
        #expect(fixtures.hostUpdates.allSatisfy { $0.action == $0.input.action })

        var draft = HostDraft(fixtures.legacyHost)
        draft.profile.keyPath = "/fixture/ed25519"
        draft.passwordChange = .replace
        draft.password = "fixture-login"
        draft.passphraseChange = .replace
        draft.passphrase = "fixture-passphrase"
        draft.suPasswordChange = .replace
        #expect(!draft.valid)
        draft.suPassword = "fixture-su"
        #expect(draft.valid)
        #expect(draft.hasUnsavedChanges)
        let (plan, material) = try #require(draft.privilegeWrite(for: fixtures.hostState))
        #expect(plan == .update(.init(expectedRevision: fixtures.hostState.revision, suPassword: .replace)))
        #expect(material?.value == "fixture-su")
        #expect(material?.description.contains("fixture-su") == false)
        let encoder = JSONEncoder()
        let legacy = try encoder.encode(draft.write)
        let json = try #require(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        let host = try #require(json["host"] as? [String: Any])
        #expect(host["keyPath"] as? String == "/fixture/ed25519")
        #expect(host["password"] as? String == "fixture-login")
        #expect(host["passphrase"] as? String == "fixture-passphrase")
        #expect(!String(decoding: legacy, as: UTF8.self).contains("fixture-su"))
        #expect(host["su_password"] == nil)

        draft.profile.keyPath = nil
        draft.suPasswordChange = .clear
        let clear = try #require(draft.privilegeWrite(for: fixtures.hostState))
        #expect(clear.0 == .update(.init(expectedRevision: fixtures.hostState.revision, suPassword: .clear)))
        #expect(clear.1 == nil)
        #expect(draft.write.host.password == "fixture-login")
        #expect(draft.write.host.passphrase == "fixture-passphrase")

        draft.suPasswordChange = .keep
        draft.passwordChange = .clear
        let keep = try #require(draft.privilegeWrite(for: fixtures.hostState))
        #expect(keep.0 == .update(.init(expectedRevision: fixtures.hostState.revision, suPassword: .keep)))
        #expect(keep.1 == nil)
        #expect(draft.write.host.password == "")
        #expect(draft.privilegeWrite(for: nil) == nil)
    }

    @Test func createUsesNoPriorHostRevisionAndAllowsKeyWithLoginPasswordAndSu() throws {
        var draft = HostDraft(nil)
        draft.profile.name = "fixture"
        draft.profile.host = "fixture.invalid"
        draft.profile.keyPath = "/fixture/ed25519"
        draft.passwordChange = .replace
        draft.password = "fixture-login"
        draft.suPasswordChange = .replace
        draft.suPassword = "fixture-su"
        #expect(draft.valid)
        let (plan, replacement) = try #require(draft.privilegeWrite(for: nil))
        #expect(plan == .create(.replace))
        #expect(replacement?.value == "fixture-su")
        #expect(draft.write.host.profile.keyPath == "/fixture/ed25519")
        #expect(draft.write.host.password == "fixture-login")
        #expect(draft.write.host.passphrase == nil)
        draft.suPasswordChange = .keep
        #expect(draft.privilegeWrite(for: nil)?.0 == .create(.keep))
    }

    @Test func oldAndIncompatibleServicesKeepTheNewAdaptersOff() throws {
        let fixtures = try PrivilegeFixtures.load()
        let workspace = Workspace()
        let mock = PrivilegeMock(fixtures)
        workspace.privilegeTaskAdapter = mock
        workspace.privilegeHostAdapter = mock
        for key in ["current", "incompatible"] {
            workspace.seedForTest(hosts: [fixtures.legacyHost],
                                  capabilities: Set(fixtures.capabilities[key] ?? []).union(["hosts.write"]),
                                  recoveryIdentity: ("fixture", "daemon-fixture"))
            #expect(workspace.privilegeTaskScope == nil)
            #expect(workspace.privilegeHostScope == nil)
            #expect(workspace.canWriteHosts)
        }
        workspace.seedForTest(capabilities: Set(fixtures.capabilities["candidate"] ?? []).union(["hosts.write"]),
                              recoveryIdentity: ("fixture", UUID().uuidString), privilegeMethods: [])
        #expect(workspace.privilegeTaskScope == nil)
        #expect(workspace.privilegeHostScope != nil)
        workspace.seedForTest(capabilities: Set(fixtures.capabilities["candidate"] ?? []).union(["hosts.write"]),
                              recoveryIdentity: ("fixture", UUID().uuidString), privilegeMethods: ["sudo", "su"])
        #expect(workspace.privilegeTaskScope != nil)
        #expect(workspace.privilegeHostScope != nil)
        workspace.privilegeTaskAdapter = nil
        workspace.privilegeHostAdapter = nil
        #expect(workspace.privilegeTaskScope == nil)
        #expect(workspace.privilegeHostScope == nil)
        #expect(mock.hostStatesRead.isEmpty)
        #expect(mock.reads == 0)
    }

    @Test func approvalTransitionsInsideOneTaskAndFullAndPasswordlessHaveExpectedCards() async throws {
        let fixtures = try PrivilegeFixtures.load()
        let adapter = PrivilegeMock(fixtures)
        let binding = scope
        let model = PrivilegeDesktopModel()
        let approval = fixtures.desktopApproval
        let authorized = try fixtures.waitingRow("sudo_password", taskID: approval.taskID, basis: .userApproved)
        let prompt = try #require(authorized.prompt)

        adapter.rows = [try fixtures.approvalRow()]
        #expect(await model.refresh(in: binding, adapter: adapter) { true })
        #expect(model.inbox.map(\.id) == [approval.taskID])
        #expect(model.locate(approval.taskID, in: binding))
        #expect(model.rows.first?.pendingPrompt(in: binding) == nil)
        adapter.nextRows = [authorized]
        await model.decide(approval, decision: .approve, now: prompt.expiresAt.addingTimeInterval(-30),
                           in: binding, adapter: adapter) { true }
        #expect(adapter.lastApproval == approval)
        #expect(adapter.lastDecision == .approve)
        #expect(model.inbox.map(\.id) == [approval.taskID])
        #expect(model.locatedTask == approval.taskID)
        #expect(model.rows.first?.pendingApproval(in: binding) == nil)
        #expect(model.rows.first?.pendingPrompt(in: binding) == prompt)
        #expect(model.rows.first?.task.approval == .userApproved)

        let full = try fixtures.waitingRow("su_password")
        let completion = try PrivilegeDesktopTask(task: #require(fixtures.tasks["sudo_ok"]))
        adapter.rows = [full, completion]
        #expect(await model.refresh(in: binding, adapter: adapter) { true })
        #expect(model.inbox.map(\.id) == [full.id])
        #expect(full.task.approval == .modeSkipped)
        #expect(full.pendingApproval(in: binding) == nil)
        #expect(full.pendingPrompt(in: binding) != nil)
        #expect(completion.pendingPrompt(in: binding) == nil)
        #expect(completion.task.commandStarted == .yes)
    }

    @Test func taskFailureStatesNeverExposeInputEvenWithAnOldPrompt() throws {
        let fixtures = try PrivilegeFixtures.load()
        let binding = scope
        let old = try #require(fixtures.desktopPrompts["su_password"])
        for key in ["approval_rejected", "approval_expired", "user_input_expired", "cancelled_before_business",
                    "authentication_failed", "unknown_outcome", "plan_changed", "unsupported"] {
            let task = try #require(fixtures.tasks[key])
            let promptBinding = DesktopPrivilegePrompt.Binding(daemonInstanceID: binding.daemonInstanceID,
                taskID: task.taskID, promptID: old.binding.promptID, planID: old.binding.planID)
            let stale = DesktopPrivilegePrompt(binding: promptBinding, plan: old.plan, challenge: old.challenge,
                                               expiresAt: old.expiresAt, saveTarget: old.saveTarget)
            let row = PrivilegeDesktopTask(task: task, prompt: stale)
            #expect(row.pendingPrompt(in: binding) == nil)
            #expect(task.errorLabel?.isEmpty == false)
        }
    }

    @Test func accountPasswordSaveTargetChecksMethodAndOverwriteAndOTPIsNeverSaved() async throws {
        let fixtures = try PrivilegeFixtures.load()
        let binding = scope
        let model = PrivilegeDesktopModel()
        let adapter = PrivilegeMock(fixtures)
        let sudo = try fixtures.waitingRow("sudo_password", state: .configured)
        let su = try fixtures.waitingRow("su_password")
        let otp = try fixtures.waitingRow("one_time_code")
        adapter.rows = [sudo, su, otp]
        #expect(await model.refresh(in: binding, adapter: adapter) { true })

        let sudoPrompt = try #require(sudo.prompt)
        let suPrompt = try #require(su.prompt)
        let otpPrompt = try #require(otp.prompt)
        let now = sudoPrompt.expiresAt.addingTimeInterval(-30)
        await model.answer("synthetic", save: true, confirmedReplacement: false, for: sudoPrompt, now: now,
                           in: binding, adapter: adapter) { true }
        await model.answer("synthetic", save: true, confirmedReplacement: true, for: otpPrompt, now: now,
                           in: binding, adapter: adapter) { true }
        #expect(adapter.answers.isEmpty)
        await model.answer("synthetic", save: true, confirmedReplacement: true, for: sudoPrompt, now: now,
                           in: binding, adapter: adapter) { true }
        await model.answer("synthetic", save: true, confirmedReplacement: false, for: suPrompt, now: now,
                           in: binding, adapter: adapter) { true }
        await model.answer("123456", save: false, confirmedReplacement: false, for: otpPrompt, now: now,
                           in: binding, adapter: adapter) { true }
        #expect(adapter.saveTargets == [.loginPassword, .suPassword, nil])
        #expect(adapter.replacements == [true, false, false])
        #expect(model.feedback(for: sudoPrompt) == .received)
        #expect(model.rows.first?.task.phase == .waitingUser)

        let contrary = DesktopPrivilegePrompt(binding: sudoPrompt.binding, plan: sudoPrompt.plan,
                                               challenge: .accountPassword, expiresAt: sudoPrompt.expiresAt,
                                               saveTarget: .suPassword)
        #expect(contrary.offeredSaveTarget(credentialState: .configured) == nil)
        #expect(sudoPrompt.offeredSaveTarget(credentialState: .unavailable) == nil)
        #expect(sudoPrompt.offeredSaveTarget(credentialState: nil) == .loginPassword)
    }

    @Test func receiptsCannotBeReplayedAndAReadFailureDisablesAnswer() async throws {
        let fixtures = try PrivilegeFixtures.load()
        let binding = scope
        let row = try fixtures.waitingRow("su_password")
        let prompt = try #require(row.prompt)
        let now = prompt.expiresAt.addingTimeInterval(-30)

        for receipt in fixtures.desktopReceipts {
            let model = PrivilegeDesktopModel()
            let adapter = PrivilegeMock(fixtures)
            adapter.rows = [row]
            adapter.receipt = receipt
            #expect(await model.refresh(in: binding, adapter: adapter) { true })
            for _ in 0..<2 {
                await model.answer("synthetic", save: false, confirmedReplacement: false, for: prompt,
                                   now: now, in: binding, adapter: adapter) { true }
            }
            #expect(adapter.answers.count == 1)
            #expect(adapter.reads == 2)
            #expect(model.feedback(for: prompt) == .init(receipt: receipt))
        }

        let adapter = PrivilegeMock(fixtures)
        let model = PrivilegeDesktopModel()
        adapter.rows = [row]
        #expect(await model.refresh(in: binding, adapter: adapter) { true })
        adapter.failedRead = true
        #expect(await !model.refresh(in: binding, adapter: adapter) { true })
        await model.answer("synthetic", save: false, confirmedReplacement: false, for: prompt,
                           now: now, in: binding, adapter: adapter) { true }
        #expect(adapter.answers.isEmpty)
    }

    @Test func droppedReceiptReadsOriginalTaskAndCancelAndExpiryAreBound() async throws {
        let fixtures = try PrivilegeFixtures.load()
        let binding = scope
        let model = PrivilegeDesktopModel()
        let adapter = PrivilegeMock(fixtures)
        let row = try fixtures.waitingRow("su_password")
        let prompt = try #require(row.prompt)
        let now = prompt.expiresAt.addingTimeInterval(-30)
        let final = try #require(fixtures.tasks["unknown_outcome"])
        let unknown = PrivilegeTask(taskID: row.id, status: final.status, phase: final.phase, approval: final.approval,
                                    commandStarted: final.commandStarted, outcomeUnknown: final.outcomeUnknown,
                                    waitingUserUntil: nil, errorCode: final.errorCode, result: final.result)
        adapter.rows = [row]
        #expect(await model.refresh(in: binding, adapter: adapter) { true })
        await model.answer("synthetic", save: false, confirmedReplacement: false, for: prompt,
                           now: prompt.expiresAt, in: binding, adapter: adapter) { true }
        await model.cancel(prompt, now: prompt.expiresAt, in: binding, adapter: adapter) { true }
        #expect(adapter.answers.isEmpty)
        #expect(adapter.cancelled.isEmpty)

        adapter.shouldDropReply = true
        adapter.nextRows = [.init(task: unknown)]
        await model.answer("synthetic", save: false, confirmedReplacement: false, for: prompt,
                           now: now, in: binding, adapter: adapter) { true }
        #expect(adapter.answers == [prompt.binding])
        #expect(model.inbox.map(\.id) == [row.id])
        #expect(model.feedback(for: prompt) == .unknown)
        #expect(model.inbox.first?.task.outcomeUnknown == true)

        let rebound = PrivilegeDesktopScope(workspace: UUID(), revision: UUID(),
                                             daemonInstanceID: binding.daemonInstanceID)
        model.bind(nil)
        adapter.rows = [row]
        adapter.nextRows = nil
        #expect(await model.refresh(in: rebound, adapter: adapter) { true })
        await model.answer("synthetic", save: false, confirmedReplacement: false, for: prompt,
                           now: now, in: rebound, adapter: adapter) { true }
        #expect(adapter.answers.count == 1)
        #expect(model.feedback(for: prompt) == .unknown)

        let fresh = PrivilegeDesktopModel()
        adapter.rows = [row]
        adapter.nextRows = nil
        #expect(await fresh.refresh(in: binding, adapter: adapter) { true })
        await fresh.cancel(prompt, now: now, in: binding, adapter: adapter) { true }
        await fresh.answer("synthetic", save: false, confirmedReplacement: false, for: prompt,
                           now: now, in: binding, adapter: adapter) { true }
        #expect(adapter.cancelled == [prompt.binding])
        #expect(adapter.answers.count == 1)
    }

    @Test func duplicateAndInstanceChangeDoNotMoveAnAnswerToAnotherTask() async throws {
        let fixtures = try PrivilegeFixtures.load()
        let adapter = PrivilegeMock(fixtures)
        let model = PrivilegeDesktopModel()
        let original = scope
        let new = PrivilegeDesktopScope(workspace: UUID(), revision: UUID(), daemonInstanceID: "daemon-restarted")
        let row = try fixtures.waitingRow("su_password")
        let prompt = try #require(row.prompt)
        let now = prompt.expiresAt.addingTimeInterval(-30)
        adapter.rows = [row]
        #expect(await model.refresh(in: original, adapter: adapter) { true })
        adapter.answerInFlight = {
            await model.answer("second", save: false, confirmedReplacement: false, for: prompt,
                               now: now, in: original, adapter: adapter) { true }
            model.bind(new)
        }
        await model.answer("first", save: false, confirmedReplacement: false, for: prompt,
                           now: now, in: original, adapter: adapter) { model.scope == original }
        #expect(adapter.answers == [prompt.binding])
        #expect(adapter.reads == 1)
        #expect(model.notice?.isEmpty == false)
        #expect(model.inbox.isEmpty)
        #expect(model.feedback(for: prompt) == nil)
        #expect(!model.locate(row.id, in: original))
    }

    @Test func notificationOnlyReReadsAndLocatesTheBoundTask() async throws {
        let fixtures = try PrivilegeFixtures.load()
        let adapter = PrivilegeMock(fixtures)
        let workspace = Workspace()
        workspace.privilegeTaskAdapter = adapter
        workspace.seedForTest(capabilities: Set(fixtures.capabilities["candidate"] ?? []),
                              recoveryIdentity: ("fixture", "daemon-fixture"), privilegeMethods: ["sudo", "su"])
        let binding = try #require(workspace.privilegeTaskScope)
        let row = try fixtures.waitingRow("su_password")
        adapter.rows = [row]
        var delivery: UNNotificationRequest?
        workspace.notifier.attachForTest { delivery = $0 }
        workspace.notifier.applyAuthorizationForTest(granted: true)
        await workspace.notifier.notifyPrivilegeTask(row.id, scope: binding)
        let request = try #require(delivery)
        #expect(request.content.categoryIdentifier.isEmpty)
        #expect(!request.content.title.contains("example-user"))
        #expect(!request.content.body.contains("root"))
        #expect(request.content.userInfo.count == 2)

        workspace.notifier.route(tapped: request.identifier, action: SystemNotifier.approveAction,
                                 deliveryRevision: binding.revision, deliveryInstance: binding.daemonInstanceID,
                                 category: SystemNotifier.approvalCategory)
        #expect(workspace.notifier.takeRoute() == nil)
        workspace.notifier.route(tapped: request.identifier, deliveryRevision: binding.revision,
                                 deliveryInstance: binding.daemonInstanceID, category: "")
        let route = try #require(workspace.notifier.takeRoute())
        #expect(await workspace.locatePrivilegeTask(route))
        #expect(workspace.credentials.privilege.locatedTask == row.id)
        #expect(adapter.reads == 1)
        #expect(adapter.answers.isEmpty)
        #expect(adapter.lastDecision == nil)
        #expect(adapter.cancelled.isEmpty)

        workspace.seedForTest(capabilities: Set(fixtures.capabilities["candidate"] ?? []),
                              recoveryIdentity: ("fixture", "daemon-restarted"))
        #expect(await !workspace.locatePrivilegeTask(route))
        #expect(adapter.reads == 1)
    }
}

extension PrivilegeDesktopTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_AUTH10_EVIDENCE_DIR"] != nil))
    func captureNativeEvidenceIfRequested() async throws {
        guard let output = ProcessInfo.processInfo.environment["AGENT2SSH_AUTH10_EVIDENCE_DIR"] else { return }
        let directory = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var json = try #require(JSONSerialization.jsonObject(with: PrivilegeFixtures.raw()) as? [String: Any])
        let expiration = ISO8601DateFormatter().string(from: .now.addingTimeInterval(120))
        var approval = try #require(json["desktop_approval"] as? [String: Any])
        approval["expires_at"] = expiration
        json["desktop_approval"] = approval
        var prompts = try #require(json["desktop_prompts"] as? [String: [String: Any]])
        for key in prompts.keys { prompts[key]?["expires_at"] = expiration }
        json["desktop_prompts"] = prompts
        var tasks = try #require(json["tasks"] as? [String: [String: Any]])
        tasks["awaiting_su_password"]?["waiting_user_until"] = expiration
        json["tasks"] = tasks
        let fixtures = try PrivilegeFixtures.decode(JSONSerialization.data(withJSONObject: json))
        let adapter = PrivilegeMock(fixtures)
        let workspace = Workspace()
        workspace.privilegeTaskAdapter = adapter
        workspace.privilegeHostAdapter = adapter
        var existing = fixtures.legacyHost
        existing.keyPath = "/fixture/id_ed25519"
        existing.group = "default"
        workspace.seedForTest(hosts: [existing], capabilities: Set(fixtures.capabilities["candidate"] ?? [])
            .union(["hosts.write"]), recoveryIdentity: ("fixture", UUID().uuidString), privilegeMethods: ["sudo", "su"])

        // Use native controls in an offscreen NSWindow. Nothing is ordered
        // front, and the workspace has no daemon or user profile.
        _ = NSApplication.shared
        for (name, original) in [("host-create", nil), ("host-edit", existing)] {
            let editor = HostEditor(workspace: workspace, original: original, loadChoices: { _ in
                ([HostGroup(id: "default", name: "default", color: "#888888", sortOrder: 0)], [])
            })
            try await capture(editor, width: 615, height: 660, to: directory.appending(path: name + ".png"))
            try await capture(editor, width: 615, height: 660,
                              to: directory.appending(path: name + "-credentials.png"), scrollToCredentials: true)
            if original == nil { #expect(adapter.hostStatesRead.isEmpty) }
        }
        #expect(adapter.hostStatesRead == [existing.name, existing.name])
        workspace.seedForTest(capabilities: Set(fixtures.capabilities["candidate"] ?? []),
                              recoveryIdentity: ("fixture", "daemon-fixture"), privilegeMethods: ["sudo", "su"])
        let scope = try #require(workspace.privilegeTaskScope)
        let model = workspace.credentials.privilege
        let waitingApproval = try fixtures.approvalRow()
        let approved = try fixtures.waitingRow("sudo_password", taskID: waitingApproval.id,
                                              basis: .userApproved, state: .configured)
        let full = try fixtures.waitingRow("su_password")
        let otp = try fixtures.waitingRow("one_time_code")
        let unknown = try PrivilegeDesktopTask(task: #require(fixtures.tasks["unknown_outcome"]))
        for (name, row) in [("approval", waitingApproval), ("sudo-verification", approved),
                            ("full-su", full), ("one-time-code", otp), ("unknown-outcome", unknown)] {
            adapter.rows = [row]
            #expect(await model.refresh(in: scope, adapter: adapter) { true })
            #expect(model.locate(row.id, in: scope))
            try await capture(ApprovalPanel(workspace: workspace, embeddedInInspector: true),
                              width: 350, height: 480, to: directory.appending(path: name + ".png"))
        }
    }

    private func capture(_ view: some View, width: CGFloat, height: CGFloat, to destination: URL,
                         scrollToCredentials: Bool = false) async throws {
        let frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        let hosting = NSHostingView(rootView: view.frame(width: width, height: height)
            .background(Color(nsColor: .windowBackgroundColor)))
        window.contentView = hosting
        defer { window.contentView = nil }
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(350))
        hosting.layoutSubtreeIfNeeded()
        if scrollToCredentials {
            let form = try #require(findScrollView(in: hosting))
            let document = try #require(form.documentView)
            let offset = max(0, document.bounds.height - form.contentView.bounds.height)
            #expect(offset > 0)
            form.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? offset : 0))
            form.reflectScrolledClipView(form.contentView)
            try await Task.sleep(for: .milliseconds(200))
        }
        let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        #expect(png.count > 4_000)
        try png.write(to: destination)
    }

    private func findScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, scroll.documentView != nil { return scroll }
        return view.subviews.lazy.compactMap { findScrollView(in: $0) }.first
    }
}
