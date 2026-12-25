import Foundation
import Testing
@testable import Agent2SSHNative

/// M04 / F57: webhook configuration revisions, independent `webhook.test` and
/// `webhook.status` capabilities, confirmed synthetic delivery, and safe
/// handling of late replies and unknown outcomes.
@Suite @MainActor struct PM22WebhookM04Tests {
    private final class Service: RulesService {
        var config: WebhookConfig
        var status: WebhookStatusView?
        var testResponse: WebhookTestResponse?
        var errors: [String: any Error] = [:]
        var delays: [String: Int] = [:]
        var calls: [String] = []
        var testRevisions: [String] = []
        var saves: [WebhookConfigUpdate] = []
        var onTest: (@MainActor () async -> Void)?
        /// Simulates a request accepted before a config change whose reply arrives later.
        var bypassRevisionCheck = false

        init(config: WebhookConfig, status: WebhookStatusView? = nil) {
            self.config = config
            self.status = status
        }

        private func record(_ name: String) async throws {
            calls.append(name)
            if let ms = delays[name], ms > 0 { try? await Task.sleep(for: .milliseconds(ms)) }
            if let error = errors[name] { throw error }
        }

        func algoPrefs() async throws -> AlgoPrefsState {
            fatalError("unused")
        }
        func saveAlgoPrefs(_ prefs: SshAlgoPrefs) async throws -> AlgoPrefsState { fatalError("unused") }
        func resetAlgoPrefs() async throws -> AlgoPrefsState { fatalError("unused") }
        func redactRules() async throws -> [RedactRuleInfo] { fatalError("unused") }
        func addRedactRule(pattern: String, replacement: String) async throws -> [RedactRuleInfo] { fatalError("unused") }
        func updateRedactRule(pattern: String, replacement: String, newPattern: String?) async throws -> [RedactRuleInfo] { fatalError("unused") }
        func deleteRedactRule(pattern: String) async throws -> [RedactRuleInfo] { fatalError("unused") }
        func resetRedactRules() async throws -> [RedactRuleInfo] { fatalError("unused") }
        func highlightRules() async throws -> [HighlightRule] { fatalError("unused") }
        func addHighlightRule(_ rule: HighlightRule) async throws -> [HighlightRule] { fatalError("unused") }
        func updateHighlightRule(keyword: String, rule: HighlightRule) async throws -> [HighlightRule] { fatalError("unused") }
        func deleteHighlightRule(keyword: String) async throws -> [HighlightRule] { fatalError("unused") }
        func resetHighlightRules() async throws -> [HighlightRule] { fatalError("unused") }

        func webhookConfig() async throws -> WebhookConfig {
            try await record("webhookConfig")
            return config
        }

        func saveWebhookConfig(_ payload: WebhookConfig) async throws -> WebhookConfig {
            saves.append(payload.updateBody)
            try await record("saveWebhook")
            let next = "cfg-" + String(format: "%08x", saves.count + 1)
            config = WebhookConfig(url: payload.url, events: payload.events,
                                   secret: payload.secret, revision: next)
            status = nil
            testResponse = nil
            return config
        }

        func webhookStatus() async throws -> WebhookStatusView {
            try await record("webhookStatus")
            if let status { return status }
            return WebhookStatusView(revision: config.revision ?? "",
                                     configured: !(config.url ?? "").isEmpty,
                                     lastTest: testResponse?.revision == config.revision ? testResponse?.delivery : nil,
                                     lastBusiness: nil)
        }

        func testWebhook(expectedRevision: String) async throws -> WebhookTestResponse {
            testRevisions.append(expectedRevision)
            if let onTest { await onTest() }
            try await record("testWebhook")
            guard bypassRevisionCheck || expectedRevision == config.revision else {
                throw DaemonError(message: "webhook configuration changed since it was confirmed",
                                  status: 409, kind: .response, code: "webhook_config_changed")
            }
            let response = testResponse ?? WebhookTestResponse(
                revision: expectedRevision,
                delivery: WebhookDeliveryRecord(kind: "test", event: "webhook_test",
                                                at: "2026-12-25T12:00:00.000Z", result: "delivered",
                                                httpStatus: 200, reason: nil))
            let liveRevision = config.revision ?? ""
            status = WebhookStatusView(revision: liveRevision, configured: true,
                                       lastTest: response.revision == liveRevision ? response.delivery : nil,
                                       lastBusiness: nil)
            return response
        }
    }

    private func readyStore(
        capabilities: Set<String> = ["webhook.test", "webhook.status"],
        config: WebhookConfig = WebhookConfig(url: "https://hooks.example/a",
                                              events: ["approval_required", "legacy_event"],
                                              secret: "s3cr3t", revision: "cfg-00000001"),
        service: Service? = nil
    ) async -> (RulesStore, Service) {
        let service = service ?? Service(config: config)
        let store = RulesStore()
        store.bind(service, revision: UUID(), capabilities: capabilities)
        await store.loadWebhook()
        return (store, service)
    }

    private func confirmTest(_ store: RulesStore) async -> Bool {
        store.beginWebhookTest()
        guard store.pendingConfirmation != nil else { return false }
        return await store.confirmPending()
    }

    private func record(result: String, status: Int? = 200, event: String = "webhook_test",
                        kind: String = "test", reason: String? = nil) -> WebhookDeliveryRecord {
        WebhookDeliveryRecord(kind: kind, event: event,
                              at: "2026-12-25T12:00:00.000Z", result: result,
                              httpStatus: status, reason: reason)
    }

    @Test func fiveKnownEventsAndUnknownSavedEventsArePreserved() async throws {
        let ids = WebhookConfig.knownEvents.map(\.id)
        #expect(ids == ["approval_required", "exec_completed", "exec_blocked",
                        "anomaly_detected", "diagnostic_error"])
        let (store, service) = await readyStore()
        #expect(store.webhookEventChoices == ids + ["legacy_event"])
        #expect(store.webhookEvents.contains("legacy_event"))
        #expect(store.webhook?.secret == nil, "可观察模型不保留密钥")
        #expect(store.webhook?.revision == "cfg-00000001")

        store.setWebhookEvent("exec_blocked", enabled: true)
        store.setWebhookEvent("diagnostic_error", enabled: true)
        #expect(await store.saveWebhook())
        let saved = try #require(service.saves.last)
        #expect(saved.events.contains("legacy_event"), "已存未知事件不丢")
        #expect(saved.events.contains("exec_blocked") && saved.events.contains("diagnostic_error"))
        #expect(saved.secret == "s3cr3t", "空输入沿用已保存密钥")
        #expect(store.webhook?.revision == "cfg-00000002")

        store.setWebhookClearSecret(true)
        #expect(await store.saveWebhook())
        #expect(service.saves.last?.secret == nil, "清除必须显式")
        #expect(store.webhookSecretConfigured == false)
    }

    @Test func capabilitiesAreNegotiatedIndependentlyAndOldDaemonStillEdits() async throws {
        let (store, service) = await readyStore(capabilities: [])
        #expect(store.webhookStatus == .ready)
        #expect(!store.webhookTestCapable && !store.webhookStatusCapable)
        store.setWebhookEvent("exec_blocked", enabled: true)
        #expect(await store.saveWebhook())
        #expect(service.saves.count == 1)
        store.beginWebhookTest()
        #expect(store.pendingConfirmation == nil)
        #expect(store.webhookTestNotice?.contains("webhook.test") == true)
        #expect(service.calls.filter { $0 == "testWebhook" || $0 == "webhookStatus" }.isEmpty)

        let testOnly = Service(config: WebhookConfig(url: "https://hooks.example/a",
                                                     events: ["exec_completed"],
                                                     secret: nil, revision: "cfg-only-test"))
        let (s2, _) = await readyStore(capabilities: ["webhook.test"], service: testOnly)
        #expect(s2.webhookTestCapable && !s2.webhookStatusCapable)
        #expect(await confirmTest(s2))
        #expect(s2.webhookTestRecord?.result == "delivered")
        #expect(s2.webhookStatusView == nil)
    }

    @Test func unconfirmedDraftOrMissingTargetNeverSendsTest() async throws {
        let (store, service) = await readyStore()
        store.setWebhookURL("https://hooks.example/changed")
        #expect(store.webhookDirty)
        store.beginWebhookTest()
        #expect(store.pendingConfirmation == nil)
        #expect(store.webhookTestNotice?.contains("尚未保存") == true)
        #expect(service.testRevisions.isEmpty)

        store.setWebhookURL("https://hooks.example/a")
        #expect(!store.webhookDirty)
        store.beginWebhookTest()
        let plan = try #require(store.pendingConfirmation)
        if case .webhookTest(let revision, _) = plan.action {
            #expect(revision == "cfg-00000001")
        } else { Issue.record("expected webhookTest confirmation") }
        store.cancelConfirmation()
        #expect(service.testRevisions.isEmpty, "取消确认不得发送")

        let empty = Service(config: WebhookConfig(url: nil, events: [], secret: nil, revision: "cfg-empty"))
        let (s2, svc2) = await readyStore(service: empty)
        s2.beginWebhookTest()
        #expect(s2.pendingConfirmation == nil)
        #expect(s2.webhookTestNotice?.contains("未配置保存的 Webhook URL") == true)
        #expect(svc2.testRevisions.isEmpty)

        let noRev = Service(config: WebhookConfig(url: "https://hooks.example/a",
                                                  events: ["exec_completed"], secret: nil, revision: nil))
        let (s3, svc3) = await readyStore(service: noRev)
        s3.beginWebhookTest()
        #expect(s3.pendingConfirmation == nil)
        #expect(s3.webhookTestNotice?.contains("缺少修订标识") == true)
        #expect(svc3.testRevisions.isEmpty)
    }

    @Test func confirmButtonClaimsOnceBeforeSheetDismissal() async throws {
        let (store, service) = await readyStore()
        store.beginWebhookTest()
        let cancelled = try #require(store.pendingConfirmation)
        store.cancelConfirmation()
        store.beginWebhookTest()
        let current = try #require(store.pendingConfirmation)
        #expect(store.confirmWebhookTest(cancelled) == nil)
        let delivery = try #require(store.confirmWebhookTest(current))
        store.cancelConfirmation()
        #expect(store.confirmWebhookTest(current) == nil)
        #expect(await delivery.value)
        #expect(service.testRevisions == ["cfg-00000001"])
    }

    @Test func draftChangedAfterClickCancelsQueuedTest() async throws {
        let (store, service) = await readyStore()
        store.beginWebhookTest()
        let current = try #require(store.pendingConfirmation)
        let delivery = try #require(store.confirmWebhookTest(current))
        store.setWebhookURL("https://hooks.example/b")
        #expect(await delivery.value == false)
        #expect(service.testRevisions.isEmpty)
    }

    @Test func http200StillInspectsDeliveryResult() async throws {
        let cases: [(String, Int?, String)] = [
            ("delivered", 200, "成功"),
            ("http_error", 500, "失败"),
            ("connect_failed", nil, "无法连接接收端"),
            ("timeout", nil, "投递超时"),
            ("unknown", nil, "结果未知"),
            ("something_new", 200, "结果未知"),
        ]
        for (result, status, expected) in cases {
            let service = Service(config: WebhookConfig(url: "https://hooks.example/a",
                                                        events: ["exec_completed"],
                                                        secret: nil, revision: "cfg-\(result)"))
            service.testResponse = WebhookTestResponse(
                revision: "cfg-\(result)",
                delivery: record(result: result, status: status))
            let (store, _) = await readyStore(service: service)
            #expect(await confirmTest(store))
            let text = WebhookPresentation.describeTest(
                record: store.webhookTestRecord, configured: true, notice: store.webhookTestNotice).text
            #expect(text.contains(expected), "\(result) should be described as \(expected): \(text)")
            #expect(service.testRevisions.count == 1, "结果未知不得重发")
        }
    }

    @Test func configChangedDuringConfirmationRefusesAndReloads() async throws {
        let (store, service) = await readyStore()
        store.beginWebhookTest()
        #expect(store.pendingConfirmation != nil)
        // Another client changes the saved target before confirmation.
        service.config = WebhookConfig(url: "https://hooks.example/other",
                                       events: ["exec_completed"], secret: nil, revision: "cfg-00000099")
        #expect(await store.confirmPending() == false)
        #expect(service.testRevisions == ["cfg-00000001"])
        #expect(store.webhook?.revision == "cfg-00000099")
        #expect(store.webhookURL == "https://hooks.example/other")
        #expect(store.webhookTestNotice?.contains("配置已被他端更改") == true)
        #expect(store.webhookTestRecord == nil)
    }

    @Test func lateReplyForOlderConfigOrInstanceNeverOverwritesCurrentState() async throws {
        let old = WebhookTestResponse(revision: "cfg-00000001",
                                      delivery: record(result: "delivered", status: 200))
        let service = Service(config: WebhookConfig(url: "https://hooks.example/a",
                                                    events: ["exec_completed"],
                                                    secret: nil, revision: "cfg-00000001"))
        service.testResponse = old
        service.bypassRevisionCheck = true
        var entered: CheckedContinuation<Void, Never>?
        var release: CheckedContinuation<Void, Never>?
        service.onTest = {
            entered?.resume()
            entered = nil
            await withCheckedContinuation { release = $0 }
        }
        let (store, _) = await readyStore(service: service)
        store.beginWebhookTest()
        let task = Task { await store.confirmPending() }
        await withCheckedContinuation { entered = $0 }
        // Config revision advances while the test is in flight; the reply for
        // the old revision must be discarded.
        service.config = WebhookConfig(url: "https://hooks.example/other",
                                       events: ["exec_completed"], secret: nil, revision: "cfg-00000002")
        release?.resume()
        _ = await task.value
        #expect(store.webhook?.revision == "cfg-00000002")
        #expect(store.webhookTestRecord == nil, "旧修订迟到回包不得覆盖新状态")
        #expect(store.webhookTestNotice?.contains("旧结果已忽略") == true)

        // Instance switch invalidates the epoch even if the config revision is identical.
        let service2 = Service(config: WebhookConfig(url: "https://hooks.example/a",
                                                     events: ["exec_completed"],
                                                     secret: nil, revision: "cfg-00000001"))
        service2.testResponse = WebhookTestResponse(revision: "cfg-00000001",
                                                    delivery: record(result: "delivered", status: 200))
        service2.delays["testWebhook"] = 40
        let (store2, _) = await readyStore(service: service2)
        store2.beginWebhookTest()
        let switching = Task { await store2.confirmPending() }
        try await Task.sleep(for: .milliseconds(10))
        store2.bind(Service(config: service2.config), revision: UUID(),
                    capabilities: ["webhook.test", "webhook.status"])
        _ = await switching.value
        #expect(store2.webhookTestRecord == nil, "实例换代后迟到回包不得写入")
        #expect(store2.busy == nil)
    }

    @Test func unknownOutcomeOnlyQueriesStatusAndNeverResends() async throws {
        let service = Service(config: WebhookConfig(url: "https://hooks.example/a",
                                                    events: ["exec_completed"],
                                                    secret: nil, revision: "cfg-00000001"))
        service.errors["testWebhook"] = DaemonError(message: "connection reset", kind: .resultUnknown)
        let (store, _) = await readyStore(service: service)
        #expect(await confirmTest(store) == false)
        #expect(service.testRevisions.count == 1, "结果未知严禁自动重发")
        #expect(service.calls.contains("webhookStatus"))
        #expect(store.webhookTestNotice?.contains("结果未知") == true)
        #expect(store.webhookTestNotice?.contains("只查询状态") == true)
    }

    @Test func statusSeparatesTestBusinessAndRejectsStaleRevision() async throws {
        let business = record(result: "http_error", status: 503,
                              event: "exec_blocked", kind: "business", reason: "receiver busy")
        let test = record(result: "delivered", status: 200)
        let status = WebhookStatusView(revision: "cfg-00000001", configured: true,
                                       lastTest: test, lastBusiness: business)
        let service = Service(config: WebhookConfig(url: "https://hooks.example/a",
                                                    events: ["exec_blocked"],
                                                    secret: nil, revision: "cfg-00000001"),
                              status: status)
        let (store, _) = await readyStore(service: service)
        #expect(store.webhookStatusView?.lastBusiness?.event == "exec_blocked")
        let testText = WebhookPresentation.describeTest(
            record: store.webhookTestRecord, configured: true, notice: store.webhookTestNotice)
        let businessText = WebhookPresentation.describeBusiness(
            status: store.webhookStatusView, config: store.webhook, notice: store.webhookStatusNotice)
        #expect(testText.tone == .success)
        #expect(businessText.tone == .error)
        #expect(businessText.text.contains("HTTP 503") && businessText.text.contains("exec_blocked"))
        #expect(businessText.text.contains("本次测试结果") == false)
        #expect(testText.text.contains("最近一次业务投递") == false)

        // A status payload from an older config revision is ignored.
        let stale = WebhookStatusView(revision: "cfg-old", configured: true,
                                      lastTest: nil, lastBusiness: nil)
        service.status = stale
        await store.loadWebhook(force: true)
        #expect(store.webhookStatusView == nil)
        #expect(store.webhookStatusNotice?.contains("状态修订与当前配置不一致") == true)
    }

    @Test func presentationAndFailureMessagesNeverExposeTargetSecretOrPayload() {
        let target = WebhookPresentation.redactedTarget("https://user:pass@hooks.example/secret/path?k=val")
        #expect(target == "https://hooks.example/…（路径与参数已隐藏）")
        #expect(!target.contains("secret") && !target.contains("pass"))
        #expect(WebhookPresentation.redactedTarget(nil).contains("未配置"))
        #expect(WebhookPresentation.revisionPrefix("abcdef1234567890") == "abcdef12")

        let codes: [(String?, Int, String)] = [
            ("webhook_not_configured", 400, "未配置保存的 Webhook URL"),
            ("webhook_invalid_target", 400, "不是有效的 http(s) 目标"),
            ("webhook_expected_revision_required", 400, "缺少配置修订标识"),
            ("webhook_config_changed", 409, "配置已被他端更改"),
            ("webhook_test_failed", 500, "未能构造测试请求"),
            (nil, 404, "不支持测试接口"),
        ]
        for (code, status, expected) in codes {
            let text = WebhookPresentation.describeTestFailure(
                DaemonError(message: "raw internal detail", status: status, kind: .response, code: code))
            #expect(text.contains(expected))
            #expect(!text.contains("raw internal detail"))
        }
        let unknown = WebhookPresentation.describeTestFailure(
            DaemonError(message: "stream dropped", kind: .resultUnknown))
        #expect(unknown.contains("结果未知") && unknown.contains("只查询状态"))
    }
}
