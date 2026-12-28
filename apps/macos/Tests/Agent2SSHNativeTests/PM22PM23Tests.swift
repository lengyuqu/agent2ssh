import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

// MARK: - Fixtures & fakes

private let defaultAlgo = SshAlgoPrefs(
    kex: "curve25519-sha256,curve25519-sha256@libssh.org",
    hostkey: "ssh-ed25519,rsa-sha2-512",
    cipherCs: "chacha20-poly1305@openssh.com,aes256-gcm@openssh.com",
    cipherSc: "aes256-gcm@openssh.com,chacha20-poly1305@openssh.com",
    macCs: "hmac-sha2-256-etm@openssh.com",
    macSc: "hmac-sha2-256-etm@openssh.com",
    compCs: "none",
    compSc: "none")

private func builtinRedactRules() -> [RedactRuleInfo] {
    [RedactRuleInfo(pattern: "password=[^ ]+", replacement: "password=[REDACTED]", isBuiltin: true)]
}

private func builtinHighlightRules() -> [HighlightRule] {
    [HighlightRule(keyword: "ERROR", name: "错误", color: "#FF0000",
                   enabled: true, isRegex: true, isCaseSensitive: true)]
}

@MainActor
private final class FakeRulesService: RulesService {
    var algoPrefs = defaultAlgo
    var customAlgo = false
    var redact = builtinRedactRules()
    var highlights = builtinHighlightRules()
    var webhook = WebhookConfig(url: "https://hooks.example/a",
                                events: ["approval_required"], secret: "s3cr3t",
                                revision: "rev-00000001")
    var webhookStatusView: WebhookStatusView?
    var webhookTestResponse: WebhookTestResponse?
    var errors: [String: any Error] = [:]
    var delays: [String: Int] = [:]
    var calls: [String] = []
    var savedAlgo: [SshAlgoPrefs] = []
    var savedRedact: [(pattern: String, replacement: String, newPattern: String?)] = []
    var savedHighlights: [(keyword: String, rule: HighlightRule)] = []
    var savedWebhookBodies: [WebhookConfigUpdate] = []
    var webhookTestExpectedRevisions: [String] = []

    private func record(_ name: String) async throws {
        calls.append(name)
        if let ms = delays[name], ms > 0 { try? await Task.sleep(for: .milliseconds(ms)) }
        if let error = errors[name] { throw error }
    }

    private func algoState() -> AlgoPrefsState {
        AlgoPrefsState(prefs: algoPrefs, custom: algoPrefs != defaultAlgo || customAlgo,
                       defaults: defaultAlgo)
    }

    func algoPrefs() async throws -> AlgoPrefsState {
        try await record("algoPrefs")
        return algoState()
    }

    func saveAlgoPrefs(_ prefs: SshAlgoPrefs) async throws -> AlgoPrefsState {
        savedAlgo.append(prefs)
        try await record("saveAlgo")
        algoPrefs = prefs
        customAlgo = true
        return algoState()
    }

    func resetAlgoPrefs() async throws -> AlgoPrefsState {
        try await record("resetAlgo")
        algoPrefs = defaultAlgo
        customAlgo = false
        return algoState()
    }

    func redactRules() async throws -> [RedactRuleInfo] {
        try await record("redactRules")
        return redact
    }

    func addRedactRule(pattern: String, replacement: String) async throws -> [RedactRuleInfo] {
        savedRedact.append((pattern, replacement, nil))
        try await record("addRedact")
        guard !redact.contains(where: { $0.pattern == pattern }) else {
            throw DaemonError(message: "rule already exists", status: 400, kind: .response)
        }
        redact.append(RedactRuleInfo(pattern: pattern, replacement: replacement, isBuiltin: false))
        return redact
    }

    func updateRedactRule(pattern: String, replacement: String,
                          newPattern: String?) async throws -> [RedactRuleInfo] {
        savedRedact.append((pattern, replacement, newPattern))
        try await record("updateRedact")
        guard let index = redact.firstIndex(where: { $0.pattern == pattern }) else {
            throw DaemonError(message: "no rule matches the pattern", status: 400, kind: .response)
        }
        let next = newPattern ?? pattern
        guard next == pattern || !redact.contains(where: { $0.pattern == next }) else {
            throw DaemonError(message: "rule already exists", status: 400, kind: .response)
        }
        redact[index] = RedactRuleInfo(pattern: next, replacement: replacement,
                                       isBuiltin: redact[index].isBuiltin)
        return redact
    }

    func deleteRedactRule(pattern: String) async throws -> [RedactRuleInfo] {
        try await record("deleteRedact")
        guard redact.contains(where: { $0.pattern == pattern }) else {
            throw DaemonError(message: "no rule matches the pattern", status: 400, kind: .response)
        }
        redact.removeAll { $0.pattern == pattern }
        return redact
    }

    func resetRedactRules() async throws -> [RedactRuleInfo] {
        try await record("resetRedact")
        redact = builtinRedactRules()
        return redact
    }

    func highlightRules() async throws -> [HighlightRule] {
        try await record("highlightRules")
        return highlights
    }

    func addHighlightRule(_ rule: HighlightRule) async throws -> [HighlightRule] {
        savedHighlights.append((rule.keyword, rule))
        try await record("addHighlight")
        guard !highlights.contains(where: { $0.keyword == rule.keyword }) else {
            throw DaemonError(message: "keyword already exists", status: 400, kind: .response)
        }
        highlights.append(rule)
        return highlights
    }

    func updateHighlightRule(keyword: String, rule: HighlightRule) async throws -> [HighlightRule] {
        savedHighlights.append((keyword, rule))
        try await record("updateHighlight")
        guard let index = highlights.firstIndex(where: { $0.keyword == keyword }) else {
            throw DaemonError(message: "no rule matches the keyword", status: 400, kind: .response)
        }
        guard rule.keyword == keyword || !highlights.contains(where: { $0.keyword == rule.keyword }) else {
            throw DaemonError(message: "keyword already exists", status: 400, kind: .response)
        }
        highlights[index] = rule
        return highlights
    }

    func deleteHighlightRule(keyword: String) async throws -> [HighlightRule] {
        try await record("deleteHighlight")
        guard highlights.contains(where: { $0.keyword == keyword }) else {
            throw DaemonError(message: "no rule matches the keyword", status: 400, kind: .response)
        }
        highlights.removeAll { $0.keyword == keyword }
        return highlights
    }

    func resetHighlightRules() async throws -> [HighlightRule] {
        try await record("resetHighlight")
        highlights = builtinHighlightRules()
        return highlights
    }

    func webhookConfig() async throws -> WebhookConfig {
        try await record("webhookConfig")
        return webhook
    }

    func saveWebhookConfig(_ config: WebhookConfig) async throws -> WebhookConfig {
        savedWebhookBodies.append(config.updateBody)
        try await record("saveWebhook")
        let nextRevision = "rev-" + String(format: "%08x", savedWebhookBodies.count + 1)
        webhook = WebhookConfig(url: config.url, events: config.events,
                                secret: config.secret, revision: nextRevision)
        webhookStatusView = nil
        webhookTestResponse = nil
        return webhook
    }

    func webhookStatus() async throws -> WebhookStatusView {
        try await record("webhookStatus")
        if let webhookStatusView { return webhookStatusView }
        return WebhookStatusView(revision: webhook.revision ?? "",
                                 configured: !(webhook.url ?? "").isEmpty,
                                 lastTest: webhookTestResponse?.delivery,
                                 lastBusiness: nil)
    }

    func testWebhook(expectedRevision: String) async throws -> WebhookTestResponse {
        webhookTestExpectedRevisions.append(expectedRevision)
        try await record("testWebhook")
        guard expectedRevision == webhook.revision else {
            throw DaemonError(message: "webhook configuration changed since it was confirmed",
                              status: 409, kind: .response, code: "webhook_config_changed")
        }
        guard let url = webhook.url, !url.isEmpty else {
            throw DaemonError(message: "no webhook URL is configured",
                              status: 400, kind: .response, code: "webhook_not_configured")
        }
        let response = webhookTestResponse ?? WebhookTestResponse(
            revision: expectedRevision,
            delivery: WebhookDeliveryRecord(kind: "test", event: "webhook_test",
                                            at: "2026-12-25T12:00:00.000Z", result: "delivered",
                                            httpStatus: 200, reason: nil))
        webhookStatusView = WebhookStatusView(revision: expectedRevision, configured: true,
                                              lastTest: response.delivery, lastBusiness: nil)
        return response
    }
}

@MainActor
private func waitUntilPM22(_ timeout: Duration = .seconds(2),
                           _ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now > deadline { throw DaemonError(message: "wait timed out") }
        try await Task.sleep(for: .milliseconds(10))
    }
}

// MARK: - PM22 RulesStore: algorithm

@Suite @MainActor struct PM22AlgorithmTests {
    @Test func loadShowsDifferencesAndSaveOnlyAffectsFutureConnections() async throws {
        let service = FakeRulesService()
        let store = RulesStore()
        store.bind(service, revision: UUID(), capabilities: ["redact.clipboard"])
        await store.loadAlgo()
        #expect(store.algoStatus == .ready)
        #expect(store.algoState?.differences.isEmpty == true)
        #expect(store.algoDraft == defaultAlgo)

        var draft = try #require(store.algoDraft)
        draft.kex = "sntrup761x25519-sha512@openssh.com"
        store.setAlgoDraft(draft)
        #expect(store.algoDirty)
        #expect(store.algoState?.differences.isEmpty == true, "编辑草稿未保存前不改变已生效读数")
        #expect(await store.saveAlgo())
        #expect(service.savedAlgo == [draft])
        #expect(store.algoState?.prefs.kex == draft.kex)
        #expect(store.algoState?.custom == true)
        #expect(store.algoState?.differences.first?.field == "kex")
        #expect(store.algoDirty == false)
        #expect(store.algoNotice?.contains("现有会话不会中断") == true)
    }

    @Test func resetConsumesOnlyTheReviewedPlanBeforeSheetDismissal() async throws {
        let service = FakeRulesService()
        service.customAlgo = true
        let store = RulesStore()
        store.bind(service, revision: UUID(), capabilities: [])
        await store.loadAlgo()
        store.beginResetAlgo()
        let cancelled = try #require(store.pendingConfirmation)
        store.cancelConfirmation()
        store.beginResetAlgo()
        let plan = try #require(store.pendingConfirmation)
        #expect(store.confirmRuleChange(cancelled, in: .algorithms) == nil)
        #expect(store.confirmWebhookTest(plan) == nil)
        let task = try #require(store.confirmRuleChange(plan, in: .algorithms))
        store.cancelConfirmation()
        #expect(store.confirmRuleChange(plan, in: .algorithms) == nil)
        #expect(await task.value)
        #expect(service.calls.filter { $0 == "resetAlgo" }.count == 1)
        #expect(store.algoState?.custom == false)

        store.beginResetAlgo()
        let stale = try #require(store.pendingConfirmation)
        let old = try #require(store.confirmRuleChange(stale, in: .algorithms))
        store.reset()
        #expect(await old.value == false)
        #expect(service.calls.filter { $0 == "resetAlgo" }.count == 1)
    }

    @Test func validationErrorKeepsDraftAndResetRequiresConfirmation() async throws {
        let service = FakeRulesService()
        service.errors["saveAlgo"] = DaemonError(message: "kex list is empty", status: 400, kind: .response)
        let store = RulesStore()
        store.bind(service, revision: UUID(), capabilities: [])
        await store.loadAlgo()
        var draft = try #require(store.algoDraft)
        draft.kex = ""
        store.setAlgoDraft(draft)
        #expect(await store.saveAlgo() == false)
        #expect(store.algoError?.contains("kex list is empty") == true)
        #expect(store.algoDirty, "保存失败保留未保存草稿")
        #expect(store.algoDraft?.kex == "")

        // Reset: cancel sends nothing, confirm sends one DELETE.
        store.beginResetAlgo()
        #expect(store.pendingConfirmation?.action == .resetAlgo)
        store.cancelConfirmation()
        #expect(await store.confirmPending() == false)
        #expect(service.calls.filter { $0 == "resetAlgo" }.isEmpty)

        store.beginResetAlgo()
        #expect(await store.confirmPending())
        #expect(service.calls.filter { $0 == "resetAlgo" }.count == 1)
        #expect(store.algoState?.custom == false)
        #expect(store.algoDraft == defaultAlgo)
        #expect(store.algoNotice?.contains("已恢复默认算法偏好") == true)
    }

    @Test func lostReplyReReadsWithoutResendingAndKeepsDraft() async throws {
        let service = FakeRulesService()
        service.errors["saveAlgo"] = DaemonError(message: "connection reset", kind: .resultUnknown)
        let store = RulesStore()
        store.bind(service, revision: UUID(), capabilities: [])
        await store.loadAlgo()
        var draft = try #require(store.algoDraft)
        draft.hostkey = "ssh-ed25519"
        store.setAlgoDraft(draft)
        #expect(await store.saveAlgo() == false)
        #expect(service.savedAlgo.count == 1, "结果未知不得自动重发")
        #expect(service.calls.filter { $0 == "algoPrefs" }.count >= 2, "应重新读取服务端状态")
        #expect(store.algoNotice?.contains("待确认") == true)
        #expect(store.algoDraft?.hostkey == "ssh-ed25519")
        #expect(store.algoDirty)
    }

    @Test func oldDaemonMissingAlgoRouteShowsUnsupported() async throws {
        let service = FakeRulesService()
        service.errors["algoPrefs"] = DaemonError(message: "Not Found", status: 404, kind: .response)
        let store = RulesStore()
        store.bind(service, revision: UUID(), capabilities: [])
        await store.loadAlgo()
        #expect(store.algoStatus == .unsupported)
        #expect(store.algoError?.contains("没有SSH 算法偏好接口") == true)
    }
}

// MARK: - PM22 RulesStore: redaction rules

@Suite @MainActor struct PM22RedactRuleTests {
    @Test func addEditRenameDeleteAndResetUseReturnedLists() async throws {
        let service = FakeRulesService()
        let store = RulesStore()
        store.bind(service, revision: UUID(), capabilities: [])
        await store.loadRedactRules()
        #expect(store.redactStatus == .ready)
        #expect(store.redactRules.count == 1)

        store.beginAddRedactRule()
        store.setRedactDraft(pattern: "sk-[A-Za-z0-9]+", replacement: "[KEY]")
        #expect(await store.saveRedactEditor())
        #expect(service.savedRedact.last?.pattern == "sk-[A-Za-z0-9]+")
        #expect(service.savedRedact.last?.replacement == "[KEY]")
        #expect(store.redactRules.count == 2)
        #expect(store.redactEditor == nil)
        #expect(store.redactNotice?.contains("已保存并已回读") == true)

        let rule = try #require(store.redactRules.first(where: { !$0.isBuiltin }))
        store.beginEditRedactRule(rule)
        store.setRedactDraft(pattern: "sk-[A-Za-z0-9]{8,}", replacement: "[SECRET]")
        #expect(await store.saveRedactEditor())
        #expect(service.savedRedact.last?.pattern == "sk-[A-Za-z0-9]+")
        #expect(service.savedRedact.last?.newPattern == "sk-[A-Za-z0-9]{8,}")
        #expect(service.savedRedact.last?.replacement == "[SECRET]")
        #expect(store.redactRules.contains(where: { $0.pattern == "sk-[A-Za-z0-9]{8,}" }))

        // Delete confirmation is frozen; cancel sends nothing.
        let renamed = try #require(store.redactRules.first(where: { $0.pattern == "sk-[A-Za-z0-9]{8,}" }))
        store.beginDeleteRedactRule(renamed)
        store.cancelConfirmation()
        #expect(await store.confirmPending() == false)
        #expect(service.calls.filter { $0 == "deleteRedact" }.isEmpty)
        store.beginDeleteRedactRule(renamed)
        let deletePlan = try #require(store.pendingConfirmation)
        #expect(store.confirmRuleChange(deletePlan, in: .algorithms) == nil)
        let deletePlanTask = try #require(store.confirmRuleChange(deletePlan, in: .redact))
        store.cancelConfirmation() // dismissal after submission
        #expect(store.confirmRuleChange(deletePlan, in: .redact) == nil)
        #expect(await deletePlanTask.value)
        #expect(store.redactRules.count == 1)
        #expect(service.calls.filter { $0 == "deleteRedact" }.count == 1)

        store.beginResetRedactRules()
        // Add a custom rule back on the service to prove reset discards edits.
        service.redact.append(RedactRuleInfo(pattern: "custom", replacement: "x", isBuiltin: false))
        await store.loadRedactRules(force: true)
        #expect(store.redactRules.count == 2)
        store.beginResetRedactRules()
        let resetPlan = try #require(store.pendingConfirmation)
        #expect(store.confirmRuleChange(resetPlan, in: .algorithms) == nil)
        let resetPlanTask = try #require(store.confirmRuleChange(resetPlan, in: .redact))
        store.cancelConfirmation() // dismissal after submission
        #expect(store.confirmRuleChange(resetPlan, in: .redact) == nil)
        #expect(await resetPlanTask.value)
        #expect(store.redactRules == builtinRedactRules())
    }

    @Test func emptyRuleSetIsObservableAfterDeletingLastRule() async throws {
        let service = FakeRulesService()
        let store = RulesStore()
        store.bind(service, revision: UUID(), capabilities: [])
        await store.loadRedactRules()
        let rule = try #require(store.redactRules.first)
        store.beginDeleteRedactRule(rule)
        #expect(await store.confirmPending())
        #expect(store.redactRules.isEmpty)
        #expect(store.redactNotice?.contains("规则集为空") == true)
    }

    @Test func cancelEditorSendsNothingAndFailureKeepsDraft() async throws {
        let service = FakeRulesService()
        service.errors["addRedact"] = DaemonError(
            message: "the pattern does not compile", status: 400, kind: .response)
        let store = RulesStore()
        store.bind(service, revision: UUID(), capabilities: [])
        await store.loadRedactRules()

        store.beginAddRedactRule()
        store.setRedactDraft(pattern: "(", replacement: "x")
        store.cancelRedactEditor()
        #expect(store.redactEditor == nil)
        #expect(service.calls.filter { $0 == "addRedact" }.isEmpty)

        store.beginAddRedactRule()
        store.setRedactDraft(pattern: "(", replacement: "x")
        #expect(await store.saveRedactEditor() == false)
        #expect(store.redactEditorError?.contains("does not compile") == true)
        #expect(store.redactEditor?.pattern == "(", "失败时编辑器草稿与错误保留")
        #expect(service.calls.filter { $0 == "addRedact" }.count == 1)
    }

    @Test func redactionEditorStaysOpenWhileStateChanges() async throws {
        let service = FakeRulesService()
        let store = RulesStore()
        store.bind(service, revision: UUID(), capabilities: [])
        await store.loadRedactRules()
        store.beginAddRedactRule()
        store.setRedactDraft(pattern: "abc", replacement: "x")
        // Refreshing the list must not discard the in-progress editor.
        await store.loadRedactRules(force: true)
        #expect(store.redactEditor?.pattern == "abc")
        #expect(store.redactEditor?.replacement == "x")
    }

    @Test func instanceChangeDropsConfirmationAndEditor() async throws {
        let service = FakeRulesService()
        let store = RulesStore()
        store.bind(service, revision: UUID(), capabilities: [])
        await store.loadRedactRules()
        store.beginAddRedactRule()
        store.setRedactDraft(pattern: "abc", replacement: "x")
        let rule = try #require(store.redactRules.first)
        store.cancelRedactEditor()
        store.beginDeleteRedactRule(rule)
        let other = FakeRulesService()
        store.bind(other, revision: UUID(), capabilities: [])
        #expect(store.pendingConfirmation == nil)
        #expect(store.redactRules.isEmpty)
        #expect(await store.confirmPending() == false)
        #expect(other.calls.isEmpty)
    }
}

// MARK: - PM22 RulesStore: highlight rules

@Suite @MainActor struct PM22HighlightRuleTests {
    @Test func validationRejectsBadColorEmptyNameAndBadRegexWithoutRequests() async throws {
        let service = FakeRulesService()
        let store = RulesStore()
        store.bind(service, revision: UUID(), capabilities: [])
        await store.loadHighlightRules()

        store.beginAddHighlightRule()
        store.setHighlightDraft(keyword: "boom", name: "", color: "#FFD166")
        #expect(await store.saveHighlightEditor() == false)
        #expect(store.highlightEditorError?.contains("名称") == true)
        #expect(service.calls.filter { $0 == "addHighlight" }.isEmpty)

        store.setHighlightDraft(name: "崩溃", color: "red")
        #expect(await store.saveHighlightEditor() == false)
        #expect(store.highlightEditorError?.contains("#RRGGBB") == true)
        #expect(service.calls.filter { $0 == "addHighlight" }.isEmpty)

        store.setHighlightDraft(keyword: "[unclosed", color: "#FFD166")
        #expect(await store.saveHighlightEditor() == false)
        #expect(store.highlightEditorError?.contains("正则表达式无效") == true)
        #expect(service.calls.filter { $0 == "addHighlight" }.isEmpty)

        store.setHighlightDraft(keyword: "ERROR: .*", name: "错误行", color: "#ff0000",
                                isCaseSensitive: true)
        #expect(await store.saveHighlightEditor())
        #expect(service.savedHighlights.last?.rule.color == "#FF0000")
        #expect(store.highlightRules.count == 2)
        #expect(store.highlightEditor == nil)
        #expect(store.highlightNotice?.contains("不改变远端原始输出与复制内容") == true)
    }

    @Test func toggleDeleteResetApplyRulesAndNotifyRenderer() async throws {
        let service = FakeRulesService()
        let store = RulesStore()
        var changes = 0
        store.onHighlightRulesChanged = { changes += 1 }
        store.bind(service, revision: UUID(), capabilities: [])
        await store.loadHighlightRules(force: true)
        #expect(store.highlightStatus == .ready)
        #expect(changes >= 1)

        let rule = try #require(store.highlightRules.first)
        await store.toggleHighlightRule(rule)
        #expect(service.savedHighlights.last?.keyword == "ERROR")
        #expect(service.savedHighlights.last?.rule.enabled == false)
        #expect(store.highlightRules.first?.enabled == false)
        #expect(changes >= 2)

        // Delete confirmation: cancel zero, confirm removes.
        let updated = try #require(store.highlightRules.first)
        store.beginDeleteHighlightRule(updated)
        store.cancelConfirmation()
        #expect(await store.confirmPending() == false)
        #expect(service.calls.filter { $0 == "deleteHighlight" }.isEmpty)
        store.beginDeleteHighlightRule(updated)
        let deletePlan = try #require(store.pendingConfirmation)
        #expect(store.confirmRuleChange(deletePlan, in: .algorithms) == nil)
        let deletePlanTask = try #require(store.confirmRuleChange(deletePlan, in: .highlight))
        store.cancelConfirmation() // dismissal after submission
        #expect(store.confirmRuleChange(deletePlan, in: .highlight) == nil)
        #expect(await deletePlanTask.value)
        #expect(store.highlightRules.isEmpty)
        #expect(store.highlightNotice?.contains("已删除") == true)

        store.beginResetHighlightRules()
        let resetPlan = try #require(store.pendingConfirmation)
        #expect(store.confirmRuleChange(resetPlan, in: .algorithms) == nil)
        let resetPlanTask = try #require(store.confirmRuleChange(resetPlan, in: .highlight))
        store.cancelConfirmation() // dismissal after submission
        #expect(store.confirmRuleChange(resetPlan, in: .highlight) == nil)
        #expect(await resetPlanTask.value)
        #expect(store.highlightRules == builtinHighlightRules())
        #expect(service.calls.filter { $0 == "resetHighlight" }.count == 1)
    }

    @Test func toggleLostReplyRebuildsFromListAndDoesNotRetry() async throws {
        let service = FakeRulesService()
        service.errors["updateHighlight"] = DaemonError(message: "connection reset", kind: .resultUnknown)
        let store = RulesStore()
        store.bind(service, revision: UUID(), capabilities: [])
        await store.loadHighlightRules()
        let rule = try #require(store.highlightRules.first)
        await store.toggleHighlightRule(rule)
        #expect(service.calls.filter { $0 == "updateHighlight" }.count == 1)
        #expect(service.calls.filter { $0 == "highlightRules" }.count >= 2)
        #expect(store.highlightNotice?.contains("待确认") == true)
    }

    @Test func oldDaemonMissingHighlightRouteShowsUnsupported() async throws {
        let service = FakeRulesService()
        service.errors["highlightRules"] = DaemonError(message: "Not Found", status: 404, kind: .response)
        let store = RulesStore()
        store.bind(service, revision: UUID(), capabilities: [])
        await store.loadHighlightRules()
        #expect(store.highlightStatus == .unsupported)
        #expect(store.highlightRules.isEmpty)
    }
}

// MARK: - PM22 RulesStore: webhook

@Suite @MainActor struct PM22WebhookTests {
    @Test func savedSecretIsNeverExposedAndBlankKeepsIt() async throws {
        let service = FakeRulesService()
        let store = RulesStore()
        store.bind(service, revision: UUID(), capabilities: [])
        await store.loadWebhook()
        #expect(store.webhookStatus == .ready)
        #expect(store.webhookSecretConfigured)
        #expect(store.webhook?.secret == nil, "store 的可观察模型不保留/暴露已保存密钥")
        #expect(store.webhookSecretInput == "")
        #expect(store.webhookURL == "https://hooks.example/a")
        #expect(store.webhookEvents == ["approval_required"])
        #expect(store.supportsClipboardRedaction == false)

        // Save with blank secret keeps the stored secret internally.
        store.setWebhookEvent("exec_completed", enabled: true)
        #expect(await store.saveWebhook())
        let retained = try #require(service.savedWebhookBodies.last)
        #expect(retained.secret == "s3cr3t", "留空保留：客户端把已存密钥原样送回 PUT，但不回显")
        #expect(retained.events == ["approval_required", "exec_completed"])
        #expect(store.webhookNotice?.contains("不回显") == true)
        #expect(store.webhookSecretInput == "")
        #expect(store.webhookDirty == false)
        #expect(store.webhookNotice?.contains("s3cr3t") == false)

        // Typed secret replaces it and is cleared from the visible draft after save.
        store.setWebhookSecretInput("new-secret")
        #expect(await store.saveWebhook())
        #expect(service.savedWebhookBodies.last?.secret == "new-secret")
        #expect(store.webhookSecretInput == "")

        // Explicit clear sends nil.
        store.setWebhookClearSecret(true)
        #expect(await store.saveWebhook())
        #expect(service.savedWebhookBodies.last?.secret == nil)
        #expect(store.webhookSecretConfigured == false)
    }

    @Test func validationUnknownReplyAndDirtyDraftPreservation() async throws {
        let service = FakeRulesService()
        let store = RulesStore()
        store.bind(service, revision: UUID(), capabilities: [])
        await store.loadWebhook()

        store.setWebhookURL("ftp://bad")
        #expect(await store.saveWebhook() == false)
        #expect(store.webhookError?.contains("http/https") == true)
        #expect(service.savedWebhookBodies.isEmpty)

        store.setWebhookURL("https://hooks.example/b")
        store.setWebhookSecretInput("typed")
        store.setWebhookClearSecret(true)
        #expect(await store.saveWebhook() == false)
        #expect(store.webhookError?.contains("同时") == true)
        #expect(service.savedWebhookBodies.isEmpty)

        store.setWebhookClearSecret(false)
        // Refresh keeps the unsaved draft.
        await store.loadWebhook(force: true)
        #expect(store.webhookURL == "https://hooks.example/b")
        #expect(store.webhookSecretInput == "typed")
        #expect(store.webhookDirty)

        service.errors["saveWebhook"] = DaemonError(message: "connection reset", kind: .resultUnknown)
        #expect(await store.saveWebhook() == false)
        #expect(service.savedWebhookBodies.count == 1)
        #expect(store.webhookNotice?.contains("待确认") == true)
        #expect(store.webhookDirty, "结果未知时保留草稿")
    }

    @Test func scopedTokenAndOldDaemonAreDistinguished() async throws {
        let service = FakeRulesService()
        service.errors["webhookConfig"] = DaemonError(
            message: "admin token required", status: 403, kind: .response)
        let store = RulesStore()
        store.bind(service, revision: UUID(), capabilities: [])
        await store.loadWebhook()
        if case .unauthorized = store.webhookStatus {} else { Issue.record("expected unauthorized") }

        let other = FakeRulesService()
        other.errors["webhookConfig"] = DaemonError(message: "Not Found", status: 404, kind: .response)
        store.bind(other, revision: UUID(), capabilities: [])
        await store.loadWebhook()
        #expect(store.webhookStatus == .unsupported)
    }
}

// MARK: - PM22 clipboard copy pipeline

@Suite @MainActor struct PM22ClipboardTests {
    private func pasteboard(_ name: String) -> NSPasteboard {
        NSPasteboard(name: NSPasteboard.Name("a2s.pm22.tests.\(name).\(UUID().uuidString)"))
    }

    private func center(writingTo pasteboard: NSPasteboard,
                        redact: @escaping @MainActor (String) async throws -> String) -> ClipboardCopyCenter {
        let center = ClipboardCopyCenter()
        center.redact = redact
        center.writeClipboard = { text in
            pasteboard.clearContents()
            return pasteboard.setString(text, forType: .string)
        }
        return center
    }

    @Test func successfulCopyWritesOnlyRedactedText() async throws {
        let board = pasteboard("success")
        board.clearContents()
        board.setString("ORIGINAL", forType: .string)
        var received: [String] = []
        let center = center(writingTo: board) { text in
            received.append(text)
            return text.replacingOccurrences(of: "token=SECRET", with: "token=[X]")
        }
        let source = UUID()
        let result = await center.copy(text: "token=SECRET rest", sourceId: source)
        #expect(received == ["token=SECRET rest"])
        #expect(result == .copied(originalBytes: 17, redactedBytes: 14))
        #expect(board.string(forType: .string) == "token=[X] rest")
        #expect(board.string(forType: .string)?.contains("SECRET") == false)
        #expect(center.hasPendingRequest == false)
    }

    @Test func ruleFailureLeavesClipboardUntouchedAndExplainsWhy() async throws {
        let board = pasteboard("rules")
        board.clearContents()
        board.setString("ORIGINAL", forType: .string)
        let center = center(writingTo: board) { _ in
            throw DaemonError(
                message: "copy redaction rules are unavailable; abort the clipboard copy",
                status: 500, kind: .response)
        }
        let result = await center.copy(text: "token=SECRET", sourceId: UUID())
        guard case .failed(let message) = result else {
            Issue.record("expected failure")
            return
        }
        #expect(message.contains("规则损坏或不可用"))
        #expect(message.contains("未写入剪贴板"))
        #expect(!message.contains("SECRET"), "错误提示不得包含原文")
        #expect(board.string(forType: .string) == "ORIGINAL")
    }

    @Test func oneMiBBoundaryAndOversizeAreEnforcedBeforeAnyRequest() async throws {
        let board = pasteboard("limit")
        board.clearContents()
        board.setString("KEEP", forType: .string)
        var calls = 0
        let center = center(writingTo: board) { text in
            calls += 1
            return "R" + text.dropFirst()
        }
        let exact = String(repeating: "a", count: ClipboardCopyCenter.maxUTF8Bytes)
        let ok = await center.copy(text: exact, sourceId: UUID())
        #expect(calls == 1, "1 MiB 边界应发给 daemon")
        if case .copied(let original, _) = ok {
            #expect(original == ClipboardCopyCenter.maxUTF8Bytes)
        } else { Issue.record("expected copied at exact limit") }

        board.clearContents()
        board.setString("KEEP", forType: .string)
        let over = String(repeating: "a", count: ClipboardCopyCenter.maxUTF8Bytes + 1)
        let refused = await center.copy(text: over, sourceId: UUID())
        guard case .failed(let message) = refused else {
            Issue.record("expected oversize refusal")
            return
        }
        #expect(calls == 1, "超限必须在本地拒绝，不发请求")
        #expect(message.contains("1 MiB"))
        #expect(board.string(forType: .string) == "KEEP")

        // Multi-byte UTF-8 counts bytes, not characters: 349526 × 3 = 1,048,578.
        let chinese = String(repeating: "中", count: 349_526)
        #expect(chinese.utf8.count == 1_048_578)
        let multi = await center.copy(text: chinese, sourceId: UUID())
        if case .failed(let message) = multi {
            #expect(message.contains("1 MiB"))
        } else { Issue.record("expected multiline-byte limit refusal") }
        #expect(calls == 1)
        #expect(board.string(forType: .string) == "KEEP")
    }

    @Test func offlineUnsupportedAndUnknownFailClosed() async throws {
        let board = pasteboard("fail-closed")
        board.clearContents()
        board.setString("KEEP", forType: .string)

        let offline = center(writingTo: board) { _ in
            throw DaemonError(message: "Waiting for the daemon.", kind: .diagnostic)
        }
        if case .failed(let message) = await offline.copy(text: "x", sourceId: UUID()) {
            #expect(message.contains("daemon 未连接"))
        } else { Issue.record("expected offline failure") }
        #expect(board.string(forType: .string) == "KEEP")

        let missingRoute = center(writingTo: board) { _ in
            throw DaemonError(message: "Not Found", status: 404, kind: .response)
        }
        if case .failed(let message) = await missingRoute.copy(text: "x", sourceId: UUID()) {
            #expect(message.contains("不支持复制脱敏"))
        } else { Issue.record("expected unsupported failure") }
        #expect(board.string(forType: .string) == "KEEP")

        let unknown = center(writingTo: board) { _ in
            throw DaemonError(message: "connection reset", kind: .resultUnknown)
        }
        if case .failed(let message) = await unknown.copy(text: "x", sourceId: UUID()) {
            #expect(message.contains("待确认"))
        } else { Issue.record("expected unknown failure") }
        #expect(board.string(forType: .string) == "KEEP")

        let empty = center(writingTo: board) { _ in "REDACTED" }
        if case .failed(let message) = await empty.copy(text: "", sourceId: UUID()) {
            #expect(message.contains("没有可复制"))
        } else { Issue.record("expected empty refusal") }
        #expect(board.string(forType: .string) == "KEEP")
    }

    @Test func newerCopySupersedesOldReplyAndPaneCloseCancels() async throws {
        let board = pasteboard("race")
        board.clearContents()
        board.setString("KEEP", forType: .string)
        var writes = 0
        let center = ClipboardCopyCenter()
        let oldReply = TestReplyGate()
        let closedReply = TestReplyGate()
        defer {
            oldReply.release()
            closedReply.release()
        }
        center.redact = { text in
            if text == "SLOW" {
                await oldReply.pause()
                return "OLD-RESULT"
            }
            if text == "CLOSE" {
                await closedReply.pause()
                return "OLD-RESULT"
            }
            return "NEW-RESULT"
        }
        center.writeClipboard = { text in
            writes += 1
            board.clearContents()
            return board.setString(text, forType: .string)
        }

        let old = Task { await center.copy(text: "SLOW", sourceId: UUID()) }
        try await oldReply.waitForRequest()
        let newer = await center.copy(text: "FAST", sourceId: UUID())
        #expect(newer == .copied(originalBytes: 4, redactedBytes: 10))
        oldReply.release()
        let oldResult = await old.value
        #expect(oldResult == .superseded, "旧响应不得覆盖新复制结果")
        #expect(writes == 1)
        #expect(board.string(forType: .string) == "NEW-RESULT")

        // Closing the source pane while its copy is in flight cancels it.
        let closedSource = UUID()
        let pending = Task { await center.copy(text: "CLOSE", sourceId: closedSource) }
        try await closedReply.waitForRequest()
        center.cancel(sourceId: closedSource)
        closedReply.release()
        let pendingResult = await pending.value
        #expect(pendingResult == .superseded)
        #expect(board.string(forType: .string) == "NEW-RESULT", "窗格关闭后不得更新剪贴板")
    }

    @Test func terminalCopyWithNoCenterFailsClosedAndReports() throws {
        let view = TerminalInputView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        view.feed(Data("token=SECRET\n".utf8))
        view.terminal.selectAll()
        var reports: [(String, Bool)] = []
        view.copyReport = { reports.append(($0, $1)) }
        view.copy(nil)
        #expect(reports.count == 1)
        #expect(reports.first?.1 == true)
        #expect(reports.first?.0.contains("复制脱敏服务不可用") == true)
        #expect(reports.first?.0.contains("SECRET") == false)

        // A context-menu / menu-bar copy reaches the same selector.
        let menu = NSMenu()
        let item = NSMenuItem(title: "复制", action: #selector(TerminalInputView.copy(_:)), keyEquivalent: "")
        item.target = view
        menu.addItem(item)
        #expect(item.action == #selector(TerminalInputView.copy(_:)))
    }

    @Test func terminalSelectionCopyUsesCenterAndCancelsOnPaneClose() async throws {
        let view = TerminalInputView(frame: NSRect(x: 0, y: 0, width: 500, height: 220))
        view.feed(Data("token=SECRET\nline2\n".utf8))
        view.terminal.selectAll()
        let board = pasteboard("terminal")
        board.clearContents()
        board.setString("ORIGINAL", forType: .string)
        let center = ClipboardCopyCenter()
        center.redact = { text in text.replacingOccurrences(of: "SECRET", with: "[X]") }
        center.writeClipboard = { text in
            board.clearContents()
            return board.setString(text, forType: .string)
        }
        view.copyCenter = center
        var reports: [(String, Bool)] = []
        view.copyReport = { reports.append(($0, $1)) }
        view.copy(nil)
        try await waitUntilPM22 { !reports.isEmpty }
        #expect(reports.first?.1 == false)
        let copied = try #require(board.string(forType: .string))
        #expect(copied.contains("[X]"))
        #expect(!copied.contains("SECRET"))
        view.cancelPendingCopy()
    }
}

// MARK: - PM22 highlight matching & rendering

@Suite @MainActor struct PM22HighlightRenderTests {
    private func cells(for text: String) -> [TerminalCell] {
        let terminal = GhosttyTerminalModel(cols: 40, rows: 4)
        terminal.feed(text)
        return terminal.frame().grid[0]
    }

    @Test func matcherHandlesCaseSensitivityRegexPlainKeywordAndWideCharacters() {
        let row = cells(for: "ERROR error ERR ok")
        let rule = HighlightRule(keyword: "ERROR", name: "err", color: "#FF0000",
                                 enabled: true, isRegex: true, isCaseSensitive: true)
        let result = TerminalHighlightMatcher.colors(cells: row, rules: [rule])
        #expect(result.keys.sorted() == [0, 1, 2, 3, 4])
        #expect(result[0]?.hex == "#FF0000")

        let insensitive = HighlightRule(keyword: "ERROR", name: "err", color: "#00FF00",
                                       enabled: true, isRegex: true, isCaseSensitive: false)
        let both = TerminalHighlightMatcher.colors(cells: row, rules: [insensitive])
        #expect(both.keys.sorted() == [0, 1, 2, 3, 4, 6, 7, 8, 9, 10])

        let disabled = HighlightRule(keyword: "ERROR", name: "err", color: "#FF0000",
                                     enabled: false, isRegex: true, isCaseSensitive: false)
        #expect(TerminalHighlightMatcher.colors(cells: row, rules: [disabled]).isEmpty)

        let plainDot = HighlightRule(keyword: ".", name: "dot", color: "#0000FF",
                                     enabled: true, isRegex: false, isCaseSensitive: true)
        let dots = TerminalHighlightMatcher.colors(cells: row, rules: [plainDot])
        #expect(dots.isEmpty, "is_regex=false 时关键词必须按字面匹配")

        let chinese = HighlightRule(keyword: "错误", name: "中文", color: "#FFFF00",
                                    enabled: true, isRegex: true, isCaseSensitive: true)
        let wideRow = cells(for: "错误 ok")
        let wide = TerminalHighlightMatcher.colors(cells: wideRow, rules: [chinese])
        // 错 at column 0 (wide), 误 at column 2 (wide); spacer tails at 1 and 3.
        #expect(Set(wide.keys) == [0, 2])
    }

    @Test func badRegexInStoredRuleIsSkippedWithoutCrashing() {
        let row = cells(for: "ERROR")
        let bad = HighlightRule(keyword: "[", name: "bad", color: "#FF0000",
                                enabled: true, isRegex: true, isCaseSensitive: false)
        #expect(TerminalHighlightMatcher.colors(cells: row, rules: [bad]).isEmpty)
    }

    @Test func terminalRenderTintsMatchedCellsWithoutChangingOutputOrCopyText() throws {
        let view = TerminalInputView(frame: NSRect(x: 0, y: 0, width: 640, height: 240))
        view.feed(Data("ERROR ok\r\nplain line\r\n".utf8))
        let plainText = view.terminal.copySelection()
        _ = plainText // no selection yet

        func render() throws -> NSBitmapImageRep {
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            return rep
        }
        func redDominantPixels(_ rep: NSBitmapImageRep) -> Int {
            var count = 0
            for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
                for x in stride(from: 0, to: rep.pixelsWide, by: 2) {
                    guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                    if color.redComponent > color.greenComponent + 0.15
                        && color.redComponent > color.blueComponent + 0.15 {
                        count += 1
                    }
                }
            }
            return count
        }
        let before = redDominantPixels(try render())
        view.highlightRules = [HighlightRule(keyword: "ERROR", name: "错误", color: "#FF0000",
                                             enabled: true, isRegex: true, isCaseSensitive: true)]
        let after = redDominantPixels(try render())
        #expect(after > before + 100, "高亮规则必须在终端渲染中实际着色（before=\(before) after=\(after)）")

        // Raw VT output and selection/copy text are untouched.
        #expect(view.visibleText().contains("ERROR ok"))
        #expect(view.visibleText().contains("plain line"))
        view.terminal.selectAll()
        #expect(view.terminal.copySelection()?.contains("ERROR ok") == true)
        #expect(view.terminal.copySelection()?.contains("plain line") == true)
    }

    @Test func daemonDecodesRulesModels() throws {
        let algo = try Daemon.decode(AlgoPrefsState.self, from: Data(
            #"{"prefs":{"kex":"k","hostkey":"h","cipher_cs":"a","cipher_sc":"b","mac_cs":"c","mac_sc":"d","comp_cs":"none","comp_sc":"none"},"custom":true,"defaults":{"kex":"k2","hostkey":"h","cipher_cs":"a","cipher_sc":"b","mac_cs":"c","mac_sc":"d","comp_cs":"none","comp_sc":"none"}}"#.utf8))
        #expect(algo.custom)
        #expect(algo.differences.map(\.field) == ["kex"])
        let rules = try Daemon.decode([RedactRuleInfo].self, from: Data(
            #"[{"pattern":"abc","replacement":"x","is_builtin":true}]"#.utf8))
        #expect(rules.first?.isBuiltin == true)
        let highlights = try Daemon.decode([HighlightRule].self, from: Data(
            ##"[{"keyword":"ERROR","name":"err","color":"#FF0000","enabled":true,"is_regex":true,"is_case_sensitive":false}]"##.utf8))
        #expect(highlights.first?.isRegex == true)
        #expect(highlights.first?.isCaseSensitive == false)
        let webhook = try Daemon.decode(WebhookConfig.self, from: Data(
            #"{"url":"https://x.example/h","events":["approval_required"],"secret":"hidden"}"#.utf8))
        #expect(webhook.url == "https://x.example/h")
        #expect(webhook.secret == "hidden")
        let clip = try Daemon.decode(ClipboardRedactResponse.self, from: Data(
            #"{"redacted":"[REDACTED]"}"#.utf8))
        #expect(clip.redacted == "[REDACTED]")
    }
}

// MARK: - PM23 diagnostics

@Suite @MainActor struct PM23DiagnosticsTests {
    private func tempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "a2s-pm23-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func logTailIsReadSanitizedTruncatedAndExported() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let logURL = dir.appending(path: "app.log")
        let content = [
            #"info daemon started pid=1234"#,
            #"warn Authorization: Bearer SUPERSECRETTOKEN"#,
            #"debug token=abc999 password: hunter2"#,
            #"json {"password":"p@ssw0rd","user":"alice"}"#,
            #"dav https://user:pass123@dav.example/path connected"#,
        ].joined(separator: "\n") + "\n"
        try content.write(to: logURL, atomically: true, encoding: .utf8)
        let log = DiagnosticsLog(directory: dir)
        await log.loadLog()
        #expect(log.logExists)
        #expect(log.logBytes == content.utf8.count)
        #expect(log.logTail.contains("info daemon started pid=1234"))
        for secret in ["SUPERSECRETTOKEN", "abc999", "hunter2", "p@ssw0rd", "pass123"] {
            #expect(!log.logTail.contains(secret), "日志尾部不得泄漏 \(secret)")
        }
        #expect(log.logTail.contains("[REDACTED]"))
        #expect(log.logError == nil)

        let exportURL = dir.appending(path: "export.log")
        try log.exportLog(to: exportURL)
        let exported = try String(contentsOf: exportURL, encoding: .utf8)
        #expect(exported.contains("info daemon started pid=1234"))
        #expect(!exported.contains("SUPERSECRETTOKEN"))
        #expect(log.logNotice?.contains("已导出") == true)
    }

    @Test func logTailTruncatesLinesAndMissingLogIsEmptyNotError() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = DiagnosticsLog(directory: dir)
        await log.loadLog()
        #expect(log.logExists == false)
        #expect(log.logTail.isEmpty)
        #expect(log.logError == nil)

        let lines = (1...260).map { "line-\($0)" }.joined(separator: "\n") + "\n"
        try lines.write(to: dir.appending(path: "app.log"), atomically: true, encoding: .utf8)
        await log.loadLog()
        #expect(log.logExists)
        #expect(log.logLines.count == DiagnosticsLog.maxTailLines)
        #expect(log.logLines.first == "line-61")
        #expect(log.logLines.last == "line-260")
        #expect(log.logTruncated)
    }

    @Test func clearLogRequiresConfirmationAndTruncatesInPlace() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let logURL = dir.appending(path: "app.log")
        try "line one\nline two\n".write(to: logURL, atomically: true, encoding: .utf8)
        let log = DiagnosticsLog(directory: dir)
        await log.loadLog()
        #expect(log.logExists)

        log.beginClearLog()
        let cancelled = try #require(log.pendingClear)
        #expect(cancelled.path == logURL.path)
        log.cancelPendingClear()
        #expect(log.confirmClearLog() == false)
        #expect(try String(contentsOf: logURL, encoding: .utf8).contains("line one"), "取消清空零写入")

        log.beginClearLog()
        log.invalidatePending()
        #expect(log.confirmClearLog() == false, "实例变化后旧确认失效")
        #expect(try String(contentsOf: logURL, encoding: .utf8).contains("line one"))

        log.beginClearLog()
        let active = try #require(log.pendingClear)
        #expect(!log.confirmClearLog(id: cancelled.id))
        #expect(log.confirmClearLog(id: active.id))
        #expect(!log.confirmClearLog(id: active.id))
        #expect(try Data(contentsOf: logURL).isEmpty)
        #expect(log.logExists)
        #expect(log.logTail.isEmpty)
        #expect(log.logBytes == 0)
        #expect(log.logNotice?.contains("已清空") == true)
    }

    @Test func diagnosticReportSanitizesAndVersionComparisonIsHonest() {
        let input = DiagnosticsReport.Input(
            appVersion: "0.6.0", appBuild: "42", osVersion: "macOS 27.2",
            daemonVersion: "0.6.0", daemonPID: 987, daemonAddress: "127.0.0.1:7799",
            daemonConfigDir: "/tmp/profile", available: true, eventStreamOnline: false,
            status: "daemon 0.6.0 · token=REPORT_SECRET", hostsLoaded: true,
            hostsReadError: nil, hostCount: 3, pendingApprovals: 2,
            logPath: "/tmp/profile/app.log", logBytes: 2048)
        let report = DiagnosticsReport.build(input)
        #expect(report.contains("0.6.0"))
        #expect(report.contains("PID：987"))
        #expect(report.contains("/tmp/profile"))
        #expect(report.contains("主机列表：已读取 3 台"))
        #expect(report.contains("待审批请求：2 条"))
        #expect(report.contains("事件流：离线"))
        #expect(!report.contains("REPORT_SECRET"), "诊断报告不得泄漏被脱敏字段")
        #expect(report.contains("[REDACTED]"))
        #expect(report.contains("不包含 daemon token"))

        #expect(DiagnosticsReport.versionComparison(app: "0.6.0", daemon: "0.6.0").differs == false)
        let mismatch = DiagnosticsReport.versionComparison(app: "0.6.0", daemon: "0.5.0")
        #expect(mismatch.differs)
        #expect(mismatch.message.contains("0.5.0"))
        let offline = DiagnosticsReport.versionComparison(app: "0.6.0", daemon: nil)
        #expect(offline.differs == false)
        #expect(offline.message.contains("未连接"))
    }

    @Test func consoleURLUsesRealDaemonAddressWithoutToken() throws {
        let url = try #require(DiagnosticsReport.consoleURL(environment: [
            "AGENT2SSH_DAEMON_ADDR": "127.0.0.1:7799",
            "AGENT2SSH_CONFIG_DIR": "/tmp/a2s-console-test",
        ]))
        #expect(url.absoluteString == "http://127.0.0.1:7799/console")
        #expect(!url.absoluteString.contains("token"))
        #expect(url.query == nil)
    }

    @Test func hostSidebarStateDistinguishesLoadingOfflineFailureAndEmpty() {
        let loading = HostSidebarState.resolve(available: true, status: "ok", hostsLoaded: false,
                                               hostsReadError: nil, hostCount: 0)
        #expect(loading == .loading)
        let offline = HostSidebarState.resolve(available: false, status: "offline",
                                               hostsLoaded: false, hostsReadError: nil, hostCount: 0)
        #expect(offline == .waitingService("offline"))
        let failed = HostSidebarState.resolve(available: true, status: "ok", hostsLoaded: true,
                                              hostsReadError: "boom", hostCount: 0)
        #expect(failed == .failed("boom"))
        let empty = HostSidebarState.resolve(available: true, status: "ok", hostsLoaded: true,
                                             hostsReadError: nil, hostCount: 0)
        #expect(empty == .empty)
        let hosts = HostSidebarState.resolve(available: true, status: "ok", hostsLoaded: true,
                                             hostsReadError: nil, hostCount: 2)
        #expect(hosts == .hosts)
        let previousFailureAfterReconnect = HostSidebarState.resolve(
            available: true, status: "ok", hostsLoaded: false, hostsReadError: nil, hostCount: 0)
        #expect(previousFailureAfterReconnect == .loading, "重新加载中不得提前显示首用引导")
    }

    @Test func macFix04ColdStartFailureClearsLifecycleAndConfigDidChangeRefreshesAllStores() async throws {
        // 1. Cold start failure against an unreachable isolated port must clear lifecycle.
        let workspace = Workspace(daemon: Daemon(settings: try DaemonSettings(environment: [
            "AGENT2SSH_CONFIG_DIR": FileManager.default.temporaryDirectory.appendingPathComponent("a2s-missing-\(UUID().uuidString)").path,
            "AGENT2SSH_DAEMON_ADDR": "127.0.0.1:1",
            "AGENT2SSH_NATIVE_CLI": "/nonexistent/agent2ssh-cli",
        ])))
        workspace.start()
        defer { workspace.stop() }
        // Discovery can spend ten seconds waiting for a daemon to become ready.
        try await waitUntilPM22(.seconds(20)) {
            !workspace.discovering && !workspace.hasActiveLifecycleForTest
        }
        #expect(!workspace.hasActiveLifecycleForTest, "冷启失败后必须清空 self.lifecycle，防止僵尸 Task 阻塞恢复")

        // 2. configDidChange must force-refresh rules (algo, redact, highlight, webhook)
        //    and recordings, pushing updated highlight rules to live terminal panes.
        let rulesService = FakeRulesService()
        rulesService.highlights = [HighlightRule(keyword: "WARN", name: "警告", color: "#FFA500",
                                                 enabled: true, isRegex: false, isCaseSensitive: true)]
        let recService = FakeRecordingService()
        let refreshWS = Workspace()
        let rev = UUID()
        refreshWS.seedForTest(online: true)
        refreshWS.rules.bind(rulesService, revision: rev, capabilities: [])
        refreshWS.recordings.bind(recService, revision: rev)
        await refreshWS.rules.loadAlgo()
        await refreshWS.rules.loadRedactRules()
        await refreshWS.rules.loadHighlightRules()
        await refreshWS.rules.loadWebhook()
        await refreshWS.recordings.loadConfig()
        let callsBefore = rulesService.calls.count
        let recCallsBefore = recService.calls.count

        // Update fake server rules to simulate a snapshot/cloud restore.
        rulesService.highlights = [HighlightRule(keyword: "CRITICAL", name: "严重", color: "#FF0000",
                                                 enabled: true, isRegex: false, isCaseSensitive: true)]
        let session = refreshWS.tabs.insert(Host(name: "lab", host: "127.0.0.1"))
        session.view.highlightRules = []

        refreshWS.configDidChange()
        try await waitUntilPM22(.seconds(20)) {
            rulesService.calls.count >= callsBefore + 4 && recService.calls.count >= recCallsBefore + 2
        }
        #expect(rulesService.calls.suffix(4).contains("algoPrefs"))
        #expect(rulesService.calls.contains("redactRules"))
        #expect(rulesService.calls.contains("highlightRules"))
        #expect(rulesService.calls.contains("webhookConfig"))
        #expect(rulesService.calls.count >= callsBefore + 4)
        #expect(recService.calls.count >= recCallsBefore + 2)
        #expect(session.view.highlightRules.map(\.keyword) == ["CRITICAL"],
                "configDidChange 必须把最新高亮规则同步到已打开的终端")
        refreshWS.tabs.endAll()
    }

    @Test func macFix04RediscoverRestartsSSEWithoutCallingDaemonStart() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("a2s-sse-recover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let token = "synthetic-token-macfix04"
        try token.write(to: root.appending(path: "daemon.token"), atomically: true, encoding: .utf8)
        let cliLog = root.appending(path: "cli-calls.log")
        let portFile = root.appending(path: "port.txt")

        let serverScript = root.appending(path: "mock_daemon.py")
        try """
        import json, os, sys, time
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

        profile = sys.argv[1]
        port_file = sys.argv[2]
        token = sys.argv[3]

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, fmt, *args): pass
            def do_GET(self):
                if self.path == "/health":
                    body = json.dumps({
                        "ok": True, "version": "0.6.1", "pid": os.getpid(),
                        "config_dir": profile, "capabilities": []
                    }).encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                elif self.path == "/events/stream":
                    if self.headers.get("Authorization") != f"Bearer {token}":
                        self.send_response(401); self.end_headers(); return
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.send_header("Cache-Control", "no-cache")
                    self.end_headers()
                    frame = b'event: agent2ssh\\ndata: {"id":"sc-1","event_type":"stream_connected"}\\n\\n'
                    self.wfile.write(frame)
                    self.wfile.flush()
                    time.sleep(5)
                elif self.path in ("/hosts", "/connections", "/proxies", "/approvals", "/host-groups", "/snippets", "/forwards", "/sessions", "/resident-sessions", "/local-environments"):
                    body = b"[]"
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                elif self.path == "/gate":
                    body = b'{"paused":false}'
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    self.send_response(404); self.end_headers()

        srv = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        with open(port_file + ".tmp", "w") as f:
            f.write(str(srv.server_address[1]))
        os.replace(port_file + ".tmp", port_file)
        srv.serve_forever()
        """.write(to: serverScript, atomically: true, encoding: .utf8)

        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-B", serverScript.path, root.path, portFile.path, token]
        try server.run()
        defer {
            if server.isRunning { server.terminate() }
            server.waitUntilExit()
        }

        // Cold Python startup can outlast a short polling window on a busy runner.
        // The server publishes the port atomically only after binding the listener.
        let portDeadline = ContinuousClock.now + .seconds(30)
        while !FileManager.default.fileExists(atPath: portFile.path) {
            guard server.isRunning else {
                throw DaemonError(message: "Mock SSE daemon exited before binding (status \(server.terminationStatus))")
            }
            guard ContinuousClock.now < portDeadline else {
                throw DaemonError(message: "Mock SSE daemon did not publish its port within 30 seconds")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let port = try String(contentsOf: portFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        try #require((UInt16(port) ?? 0) > 0)

        let fakeCLI = root.appending(path: "fake-cli")
        try """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(cliLog.path)'
        if [ "$1" = "daemon" ] && [ "$2" = "status" ]; then
          printf '{"config_dir":"%s","pid_lock":"held","record":{"state":"pid","pid":%d},"observation":{"state":"live"},"health":{"state":"reporting","pid":%d,"same_pid":true,"config_dir_matches":true},"next_step":"ready"}\\n' '\(root.path)' '\(server.processIdentifier)' '\(server.processIdentifier)'
          exit 0
        fi
        exit 1
        """.write(to: fakeCLI, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCLI.path)

        let daemon = Daemon(settings: try DaemonSettings(environment: [
            "AGENT2SSH_CONFIG_DIR": root.path,
            "AGENT2SSH_DAEMON_ADDR": "127.0.0.1:\(port)",
            "AGENT2SSH_NATIVE_CLI": fakeCLI.path,
        ]))
        let workspace = Workspace(daemon: daemon)
        defer { workspace.stop() }

        await workspace.rediscoverDaemon()
        #expect(workspace.available)
        let sseDeadline = ContinuousClock.now + .seconds(3)
        while !workspace.eventStreamOnline && ContinuousClock.now < sseDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(workspace.eventStreamOnline, "rediscoverDaemon 成功后必须重新拉起 SSE 事件流")
        let cliCalls = (try? String(contentsOf: cliLog, encoding: .utf8)) ?? ""
        #expect(!cliCalls.contains("daemon start"), "rediscoverDaemon 不得调用 daemon start")
    }
}

@MainActor private final class FakeRecordingService: RecordingService {
    var calls: [String] = []
    func recordingConfig() async throws -> RecordingConfig {
        calls.append("recordingConfig")
        return RecordingConfig(enabled: false)
    }
    func setRecordingEnabled(_ enabled: Bool) async throws -> RecordingConfig {
        calls.append("setRecordingEnabled")
        return RecordingConfig(enabled: enabled)
    }
    func listRecordings() async throws -> [RecordingInfo] {
        calls.append("listRecordings")
        return []
    }
    func readRecording(id: String) async throws -> RecordingContent {
        calls.append("readRecording")
        let info = RecordingInfo(id: id, host: "lab", createdAt: "2026-12-23T00:00:00Z",
                                 durationSeconds: 0, width: 80, height: 24, sizeBytes: 0)
        return RecordingContent(info: info, content: "")
    }
    func deleteRecording(id: String) async throws -> RecordingInfo {
        calls.append("deleteRecording")
        return RecordingInfo(id: id, host: "lab", createdAt: "2026-12-23T00:00:00Z",
                             durationSeconds: 0, width: 80, height: 24, sizeBytes: 0)
    }
}
