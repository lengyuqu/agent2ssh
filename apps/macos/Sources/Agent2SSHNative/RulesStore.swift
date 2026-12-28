import Foundation
import Observation

struct RedactEditorDraft: Equatable, Sendable {
    let originalPattern: String?
    var pattern: String
    var replacement: String
    var isNew: Bool { originalPattern == nil }
}

struct HighlightEditorDraft: Equatable, Sendable {
    let originalKeyword: String?
    var keyword: String
    var name: String
    var color: String
    var enabled: Bool
    var isRegex: Bool
    var isCaseSensitive: Bool
    var isNew: Bool { originalKeyword == nil }
}

enum WebhookResultTone: Equatable, Sendable {
    case success
    case error
    case unknown
    case neutral
    case muted
}

/// Pure presentation rules for the webhook pane. Every rendered string is
/// controlled: a target is reduced to scheme/host/port, and no signing secret,
/// request body or command ever reaches the UI, dialogs or logs.
enum WebhookPresentation {
    static func redactedTarget(_ url: String?) -> String {
        let trimmed = (url ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return L("（未配置 URL）") }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            return L("（无法解析的 URL，已隐藏）")
        }
        let port = components.port.map { ":\($0)" } ?? ""
        return L("\(scheme)://\(host)\(port)/…（路径与参数已隐藏）")
    }

    static func revisionPrefix(_ revision: String?) -> String {
        let trimmed = (revision ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L("（无修订标识）") : String(trimmed.prefix(8))
    }

    static func describeRecord(_ record: WebhookDeliveryRecord) -> (text: String, tone: WebhookResultTone) {
        let reason = (record.reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = reason.isEmpty ? "" : L("（\(reason)）")
        switch record.result {
        case "delivered" where (200..<300).contains(record.httpStatus ?? 0):
            return (L("成功：接收端返回 HTTP \(record.httpStatus ?? 0)（2xx）。"), .success)
        case "delivered":
            return (L("结果未知：daemon 报告 delivered，但 HTTP 状态 \(record.httpStatus.map(String.init) ?? L("缺失")) 不在 2xx 范围。"), .unknown)
        case "http_error":
            return (L("失败：接收端返回 HTTP \(record.httpStatus.map(String.init) ?? L("未知"))\(suffix)。"), .error)
        case "connect_failed":
            return (L("失败：无法连接接收端\(suffix)。"), .error)
        case "timeout":
            return (L("失败：投递超时（10 秒内未收到接收端响应）\(suffix)。"), .error)
        case "unknown":
            return (L("结果未知：请求可能已发送并生效，无法确认接收端是否处理\(suffix)；不会自动重试。"), .unknown)
        default:
            return (L("结果未知：daemon 返回了无法识别的投递结果 [\(record.result)]。"), .unknown)
        }
    }

    static func describeTest(record: WebhookDeliveryRecord?, configured: Bool,
                             notice: String?) -> (text: String, tone: WebhookResultTone) {
        if let notice, !notice.isEmpty { return (L("本次测试结果：\(notice)"), noticeTone(notice)) }
        if !configured {
            return (L("本次测试结果：未配置保存的 Webhook URL（已停用），无法发送测试投递。"), .muted)
        }
        guard let record else {
            return (L("本次测试结果：尚无测试记录（未发送过测试，或 daemon 重启后记录清空）。"), .neutral)
        }
        let detail = describeRecord(record)
        return (L("本次测试结果：\(detail.text) · 时间 \(P3Date.display(record.at)) · 事件 \(record.event)。"), detail.tone)
    }

    static func describeBusiness(status: WebhookStatusView?, config: WebhookConfig?,
                                 notice: String?) -> (text: String, tone: WebhookResultTone) {
        let configured = !(config?.url ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !configured {
            return (L("最近一次业务投递：未配置保存的 Webhook URL（已停用），不会发送业务通知。"), .muted)
        }
        if let notice, !notice.isEmpty {
            return (L("最近一次业务投递：\(notice)"), .muted)
        }
        if (config?.events ?? []).isEmpty {
            return (L("最近一次业务投递：当前未订阅任何事件，不会发送业务通知。"), .muted)
        }
        guard let record = status?.lastBusiness else {
            return (L("最近一次业务投递：尚无业务投递记录（当前订阅事件尚未发生，或 daemon 重启后记录清空）。"), .neutral)
        }
        if !(config?.events ?? []).contains(record.event) {
            return (L("最近一次业务投递：事件 \(record.event) 当前未订阅，不会发送业务通知。"), .muted)
        }
        let detail = describeRecord(record)
        return (L("最近一次业务投递：\(detail.text) · 事件 \(record.event) · 时间 \(P3Date.display(record.at))。"), detail.tone)
    }

    static func describeTestFailure(_ error: any Error) -> String {
        if let daemon = error as? DaemonError {
            switch daemon.code {
            case "webhook_not_configured":
                return L("未配置保存的 Webhook URL，测试未发送。")
            case "webhook_invalid_target":
                return L("已保存的 Webhook URL 不是有效的 http(s) 目标，测试未发送。")
            case "webhook_expected_revision_required":
                return L("缺少配置修订标识，测试未发送；请刷新后重试。")
            case "webhook_config_changed":
                return L("配置已被他端更改，本次测试未发送；请核对最新配置后重新确认。")
            case "webhook_test_failed":
                return L("daemon 未能构造测试请求，测试未发送。")
            default:
                break
            }
            if daemon.kind == .resultUnknown {
                return L("结果未知：测试请求可能已发送并生效，但未收到 daemon 结果；只查询状态，不会自动重试。")
            }
            if daemon.status == 404 {
                return L("当前 daemon 不支持测试接口，测试未发送；仍可编辑已有配置。")
            }
            if daemon.status == 401 || daemon.status == 403 {
                return L("当前令牌无权发送测试，测试未发送。")
            }
            if daemon.status == 409 {
                return L("配置已被他端更改，本次测试未发送；请核对最新配置后重新确认。")
            }
            return L("测试被拒绝（HTTP \(daemon.status.map(String.init) ?? L("未知"))）：\(daemon.message)；未自动重试。")
        }
        let failure = P3RequestFailure.classify(error)
        switch failure {
        case .offline:
            return L("无法连接 daemon，测试未发送；不会自动重试。")
        case .resultUnknown:
            return L("结果未知：测试请求可能已发送并生效，但未收到 daemon 结果；只查询状态，不会自动重试。")
        case .unsupported:
            return L("当前 daemon 不支持测试接口，测试未发送；仍可编辑已有配置。")
        case .unauthorized:
            return L("当前令牌无权发送测试，测试未发送。")
        case .invalid, .conflict, .remote, .failed:
            return L("测试失败：\(failure.daemonMessage)；未自动重试。")
        }
    }

    private static func noticeTone(_ notice: String) -> WebhookResultTone {
        if notice.contains("结果未知") || notice.contains("可能已发送") { return .unknown }
        if notice.contains("投递中") || notice.contains("等待确认") { return .neutral }
        return .error
    }
}

struct RulesConfirmation: Identifiable, Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case resetAlgo
        case deleteRedact(String)
        case resetRedact
        case deleteHighlight(String)
        case resetHighlight
        case webhookTest(configRevision: String, confirmation: String)
    }

    let id = UUID()
    let action: Action
    let epoch: UUID

    enum Section { case algorithms, redact, highlight, webhook }

    var section: Section {
        switch action {
        case .resetAlgo: .algorithms
        case .deleteRedact, .resetRedact: .redact
        case .deleteHighlight, .resetHighlight: .highlight
        case .webhookTest: .webhook
        }
    }

    var title: String {
        switch action {
        case .resetAlgo: L("恢复默认算法偏好？")
        case .deleteRedact: L("删除脱敏规则？")
        case .resetRedact: L("恢复默认脱敏规则？")
        case .deleteHighlight: L("删除终端高亮规则？")
        case .resetHighlight: L("恢复默认终端高亮规则？")
        case .webhookTest: L("发送 Webhook 测试投递？")
        }
    }

    var message: String {
        switch action {
        case .resetAlgo:
            L("将删除已保存的算法覆盖，改回内置安全默认值。仅影响之后建立的 SSH 连接，不会断开或重协商现有会话。")
        case .deleteRedact(let pattern):
            L("将删除脱敏规则：\n模式：\(pattern)\n\n删除后，这类内容可能不再在审计、日志、Webhook 或剧本结果中被替换。此操作不可撤销（可稍后用「恢复默认规则」恢复内置项）。")
        case .resetRedact:
            L("将丢弃所有自定义脱敏规则并恢复内置规则集。已保存的审计与日志可能包含按旧规则处理过的内容。")
        case .deleteHighlight(let keyword):
            L("将删除终端高亮规则（模式：\(keyword)）。仅影响客户端终端的显示高亮，不改动远端原始输出与复制内容。")
        case .resetHighlight:
            L("将丢弃所有自定义终端高亮规则并恢复内置规则集。仅影响客户端终端显示。")
        case .webhookTest(_, let confirmation): confirmation
        }
    }

    var confirmTitle: String {
        switch action {
        case .resetAlgo: L("恢复默认")
        case .deleteRedact, .deleteHighlight: L("删除规则")
        case .resetRedact, .resetHighlight: L("恢复默认规则")
        case .webhookTest: L("发送测试")
        }
    }

    var isDestructive: Bool {
        switch action {
        case .deleteRedact, .deleteHighlight: true
        case .resetAlgo, .resetRedact, .resetHighlight, .webhookTest: false
        }
    }
}

/// PM22: SSH algorithm prefs, audit redaction rules, webhook config, terminal
/// highlight rules. The clipboard redaction pipeline lives in
/// `ClipboardCopyCenter`; this store only exposes the rules and the relevant
/// admin routes. Audit redaction (`/redact/rules`) and copy redaction
/// (`/redact/clipboard`, `copy_redact_rules.json`) are deliberately separate.
@MainActor @Observable
final class RulesStore {
    enum Busy: Equatable, Sendable {
        case algoSave
        case algoReset
        case redactAdd
        case redactUpdate(String)
        case redactDelete(String)
        case redactReset
        case highlightAdd
        case highlightUpdate(String)
        case highlightDelete(String)
        case highlightReset
        case webhookSave
        case webhookTest
    }

    @ObservationIgnored private var service: (any RulesService)?
    private(set) var revision: UUID?
    private(set) var capabilities: Set<String> = []
    @ObservationIgnored private(set) var epoch = UUID()

    @ObservationIgnored var onHighlightRulesChanged: (@MainActor () -> Void)?

    private(set) var busy: Busy?
    private(set) var pendingConfirmation: RulesConfirmation?

    // MARK: Algorithm preferences

    private(set) var algoStatus: P3SectionState = .unknown
    private(set) var algoState: AlgoPrefsState?
    private(set) var algoLoaded = false
    private(set) var algoLoading = false
    private(set) var algoDirty = false
    private(set) var algoDraft: SshAlgoPrefs?
    private(set) var algoError: String?
    private(set) var algoNotice: String?

    // MARK: Audit redaction rules

    private(set) var redactStatus: P3SectionState = .unknown
    private(set) var redactRules: [RedactRuleInfo] = []
    private(set) var redactLoaded = false
    private(set) var redactLoading = false
    private(set) var redactError: String?
    private(set) var redactNotice: String?
    private(set) var redactEditor: RedactEditorDraft?
    private(set) var redactEditorError: String?

    // MARK: Highlight rules

    private(set) var highlightStatus: P3SectionState = .unknown
    private(set) var highlightRules: [HighlightRule] = []
    private(set) var highlightLoaded = false
    private(set) var highlightLoading = false
    private(set) var highlightError: String?
    private(set) var highlightNotice: String?
    private(set) var highlightEditor: HighlightEditorDraft?
    private(set) var highlightEditorError: String?

    // MARK: Webhook

    private(set) var webhookStatus: P3SectionState = .unknown
    private(set) var webhook: WebhookConfig?
    private(set) var webhookLoaded = false
    private(set) var webhookLoading = false
    private(set) var webhookError: String?
    private(set) var webhookNotice: String?
    private(set) var webhookSecretConfigured = false
    private(set) var webhookURL = ""
    private(set) var webhookEvents: Set<String> = []
    private(set) var webhookSecretInput = ""
    private(set) var webhookClearSecret = false
    @ObservationIgnored private var savedWebhookSecret: String?

    /// `webhook.test` and `webhook.status` are negotiated independently from
    /// `/webhook/config` so an older daemon can still edit its saved config.
    private(set) var webhookTestCapable = false
    private(set) var webhookStatusCapable = false
    private(set) var webhookStatusView: WebhookStatusView?
    private(set) var webhookTestRecord: WebhookDeliveryRecord?
    private(set) var webhookTestNotice: String?
    private(set) var webhookStatusNotice: String?

    var webhookTestBusy: Bool { busy == .webhookTest }
    var webhookDirty: Bool {
        guard let webhook else { return false }
        if (webhook.url ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            != webhookURL.trimmingCharacters(in: .whitespacesAndNewlines) { return true }
        if !webhookSecretInput.isEmpty || webhookClearSecret { return true }
        return Set(webhook.events) != webhookEvents
    }

    var bound: Bool { service != nil }
    var supportsClipboardRedaction: Bool {
        bound && capabilities.contains("redact.clipboard")
    }

    /// Events shown in the editor: the known set plus anything already stored.
    var webhookEventChoices: [String] {
        var ids = WebhookConfig.knownEvents.map(\.id)
        for event in webhookEvents.sorted() where !ids.contains(event) {
            ids.append(event)
        }
        return ids
    }

    /// In edit mode the pattern is the rule's identity; renaming is sent as
    /// `new_pattern` so the daemon can keep one atomic update.
    var redactEditorIsNew: Bool { redactEditor?.isNew ?? true }

    // MARK: Binding

    func bind(_ service: (any RulesService)?, revision: UUID?, capabilities: Set<String>) {
        guard let service, let revision else {
            if self.service != nil || self.revision != nil { clearInstanceState() }
            self.service = nil
            self.revision = nil
            self.capabilities = []
            return
        }
        if self.revision != revision || self.service == nil {
            clearInstanceState()
            self.revision = revision
        }
        self.service = service
        self.capabilities = capabilities
        webhookTestCapable = capabilities.contains("webhook.test")
        webhookStatusCapable = capabilities.contains("webhook.status")
    }

    func reset() {
        clearInstanceState()
        service = nil
        revision = nil
        capabilities = []
    }

    private func clearInstanceState() {
        let hadHighlights = !highlightRules.isEmpty
        epoch = UUID()
        busy = nil
        pendingConfirmation = nil
        algoStatus = .unknown
        algoState = nil
        algoLoaded = false
        algoLoading = false
        algoDirty = false
        algoDraft = nil
        algoError = nil
        algoNotice = nil
        redactStatus = .unknown
        redactRules = []
        redactLoaded = false
        redactLoading = false
        redactError = nil
        redactNotice = nil
        redactEditor = nil
        redactEditorError = nil
        highlightStatus = .unknown
        highlightRules = []
        highlightLoaded = false
        highlightLoading = false
        highlightError = nil
        highlightNotice = nil
        highlightEditor = nil
        highlightEditorError = nil
        webhookStatus = .unknown
        webhook = nil
        webhookLoaded = false
        webhookLoading = false
        webhookError = nil
        webhookNotice = nil
        webhookSecretConfigured = false
        webhookURL = ""
        webhookEvents = []
        webhookSecretInput = ""
        webhookClearSecret = false
        savedWebhookSecret = nil
        webhookTestCapable = false
        webhookStatusCapable = false
        webhookStatusView = nil
        webhookTestRecord = nil
        webhookTestNotice = nil
        webhookStatusNotice = nil
        if hadHighlights { onHighlightRulesChanged?() }
    }

    // MARK: - Algorithm preferences

    func loadAlgo(force: Bool = false) async {
        guard bound, let service, !algoLoading else { return }
        if algoLoaded && !force { return }
        let current = epoch
        algoLoading = true
        defer { if current == epoch { algoLoading = false } }
        do {
            let response = try await service.algoPrefs()
            guard current == epoch else { return }
            algoState = response
            algoLoaded = true
            algoStatus = .ready
            algoError = nil
            if !algoDirty || algoDraft == nil {
                algoDraft = response.prefs
                algoDirty = false
            }
        } catch {
            guard current == epoch else { return }
            let classified = P3SectionState.classify(error, subject: L("SSH 算法偏好"))
            if algoState == nil { algoStatus = classified.state }
            algoError = classified.message
        }
    }

    func setAlgoDraft(_ prefs: SshAlgoPrefs) {
        if algoDraft == nil { algoDraft = prefs } else { algoDraft = prefs }
        algoDirty = algoDraft != algoState?.prefs
    }

    @discardableResult
    func saveAlgo() async -> Bool {
        guard bound, let service, let current = begin(.algoSave) else { return false }
        algoNotice = nil
        algoError = nil
        defer { finish(current, .algoSave) }
        guard algoStatus == .ready, let draft = algoDraft else { return false }
        guard algoDirty else {
            algoError = L("没有需要保存的算法偏好修改。")
            return false
        }
        do {
            let response = try await service.saveAlgoPrefs(draft)
            guard current == epoch else { return true }
            algoState = response
            algoDraft = response.prefs
            algoDirty = false
            algoNotice = L("算法偏好已保存并已回读：共 \(response.differences.count) 项与默认值不同。修改仅影响之后建立的 SSH 连接，现有会话不会中断或重新协商。")
            return true
        } catch {
            guard current == epoch else { return true }
            let failure = P3RequestFailure.classify(error)
            if failure.isUnknown {
                await loadAlgo(force: true)
                algoNotice = L("保存结果待确认：已重新读取服务端算法偏好供核对，未自动重发；未保存的草稿仍保留。")
            } else {
                algoError = failure.message(context: L("保存算法偏好"))
            }
            return false
        }
    }

    func beginResetAlgo() {
        beginConfirmation(.resetAlgo)
    }

    // MARK: - Audit redaction rules

    func loadRedactRules(force: Bool = false) async {
        guard bound, let service, !redactLoading else { return }
        if redactLoaded && !force { return }
        let current = epoch
        redactLoading = true
        defer { if current == epoch { redactLoading = false } }
        do {
            let rows = try await service.redactRules()
            guard current == epoch else { return }
            redactRules = rows
            redactLoaded = true
            redactStatus = .ready
            redactError = nil
        } catch {
            guard current == epoch else { return }
            let classified = P3SectionState.classify(error, subject: L("脱敏规则"))
            if redactStatus != .ready { redactStatus = classified.state }
            redactError = classified.message
        }
    }

    func beginAddRedactRule() {
        guard redactStatus == .ready, redactEditor == nil, busy == nil else { return }
        redactEditor = RedactEditorDraft(originalPattern: nil, pattern: "", replacement: "")
        redactEditorError = nil
    }

    func beginEditRedactRule(_ rule: RedactRuleInfo) {
        guard redactStatus == .ready, redactEditor == nil, busy == nil else { return }
        redactEditor = RedactEditorDraft(originalPattern: rule.pattern, pattern: rule.pattern,
                                         replacement: rule.replacement)
        redactEditorError = nil
    }

    func setRedactDraft(pattern: String? = nil, replacement: String? = nil) {
        guard var draft = redactEditor else { return }
        if let pattern { draft.pattern = pattern }
        if let replacement { draft.replacement = replacement }
        redactEditor = draft
    }

    func cancelRedactEditor() {
        guard busy == nil else { return }
        redactEditor = nil
        redactEditorError = nil
    }

    @discardableResult
    func saveRedactEditor() async -> Bool {
        guard let draft = redactEditor else { return false }
        guard draft.pattern.isEmpty == false else {
            redactEditorError = L("脱敏规则的模式不能为空。")
            return false
        }
        let action: Busy = draft.isNew ? .redactAdd : .redactUpdate(draft.originalPattern ?? draft.pattern)
        guard bound, let service, let current = begin(action) else { return false }
        redactNotice = nil
        redactError = nil
        redactEditorError = nil
        defer { finish(current, action) }
        do {
            let rows: [RedactRuleInfo]
            if let original = draft.originalPattern {
                let renamed = draft.pattern == original ? nil : draft.pattern
                rows = try await service.updateRedactRule(
                    pattern: original, replacement: draft.replacement, newPattern: renamed)
            } else {
                rows = try await service.addRedactRule(pattern: draft.pattern,
                                                       replacement: draft.replacement)
            }
            guard current == epoch else { return true }
            redactRules = rows
            redactLoaded = true
            redactEditor = nil
            redactEditorError = nil
            redactNotice = L("脱敏规则已保存并已回读：当前共 \(rows.count) 条规则。") + (rows.isEmpty ? L("规则集为空，敏感内容将不会被脱敏！") : "")
            return true
        } catch {
            guard current == epoch else { return true }
            let failure = P3RequestFailure.classify(error)
            if failure.isUnknown {
                await loadRedactRules(force: true)
                redactEditorError = L("保存结果待确认：已重新读取规则列表供核对，未自动重发。请确认后再决定是否再次保存。")
            } else {
                redactEditorError = failure.message(context: L("保存脱敏规则"))
            }
            return false
        }
    }

    func beginDeleteRedactRule(_ rule: RedactRuleInfo) {
        guard redactStatus == .ready, redactEditor == nil else { return }
        beginConfirmation(.deleteRedact(rule.pattern))
    }

    func beginResetRedactRules() {
        guard redactStatus == .ready else { return }
        beginConfirmation(.resetRedact)
    }

    // MARK: - Highlight rules

    func loadHighlightRules(force: Bool = false) async {
        guard bound, let service, !highlightLoading else { return }
        if highlightLoaded && !force { return }
        let current = epoch
        highlightLoading = true
        defer { if current == epoch { highlightLoading = false } }
        do {
            let rows = try await service.highlightRules()
            guard current == epoch else { return }
            applyHighlights(rows)
        } catch {
            guard current == epoch else { return }
            let classified = P3SectionState.classify(error, subject: L("终端高亮规则"))
            if highlightStatus != .ready { highlightStatus = classified.state }
            highlightError = classified.message
        }
    }

    /// Called after binding so existing terminal views pick up the daemon's
    /// highlight rules without the settings page ever being opened.
    func loadHighlightRulesForRendering() async {
        guard bound, !highlightLoading else { return }
        if highlightLoaded && highlightStatus == .ready { return }
        await loadHighlightRules(force: true)
    }

    private func applyHighlights(_ rows: [HighlightRule]) {
        highlightRules = rows
        highlightLoaded = true
        highlightStatus = .ready
        highlightError = nil
        onHighlightRulesChanged?()
    }

    func beginAddHighlightRule() {
        guard highlightStatus == .ready, highlightEditor == nil, busy == nil else { return }
        highlightEditor = HighlightEditorDraft(originalKeyword: nil, keyword: "", name: "",
                                               color: "#FFD166", enabled: true,
                                               isRegex: true, isCaseSensitive: false)
        highlightEditorError = nil
    }

    func beginEditHighlightRule(_ rule: HighlightRule) {
        guard highlightStatus == .ready, highlightEditor == nil, busy == nil else { return }
        highlightEditor = HighlightEditorDraft(originalKeyword: rule.keyword, keyword: rule.keyword,
                                               name: rule.name, color: rule.color, enabled: rule.enabled,
                                               isRegex: rule.isRegex, isCaseSensitive: rule.isCaseSensitive)
        highlightEditorError = nil
    }

    func setHighlightDraft(keyword: String? = nil, name: String? = nil, color: String? = nil,
                           enabled: Bool? = nil, isRegex: Bool? = nil, isCaseSensitive: Bool? = nil) {
        guard var draft = highlightEditor else { return }
        if let keyword { draft.keyword = keyword }
        if let name { draft.name = name }
        if let color { draft.color = color }
        if let enabled { draft.enabled = enabled }
        if let isRegex { draft.isRegex = isRegex }
        if let isCaseSensitive { draft.isCaseSensitive = isCaseSensitive }
        highlightEditor = draft
    }

    func cancelHighlightEditor() {
        guard busy == nil else { return }
        highlightEditor = nil
        highlightEditorError = nil
    }

    /// Client-side checks that the daemon does not perform: it validates color
    /// format but explicitly leaves JavaScript regex syntax to the renderer, so
    /// a bad pattern would otherwise be accepted and silently never highlight.
    func validateHighlightDraft(_ draft: HighlightEditorDraft) -> String? {
        guard !draft.keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return L("关键词/正则表达式不能为空。")
        }
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return L("规则名称不能为空。") }
        guard name.count <= 100 else { return L("规则名称不能超过 100 个字符。") }
        guard HighlightColor(hex: draft.color) != nil else {
            return L("颜色必须是 #RRGGBB 格式（例如 #FFD166）。")
        }
        if draft.isRegex, let problem = TerminalHighlightMatcher.validatePattern(
            draft.keyword, caseSensitive: draft.isCaseSensitive) {
            return problem
        }
        return nil
    }

    @discardableResult
    func saveHighlightEditor() async -> Bool {
        guard let draft = highlightEditor else { return false }
        if let problem = validateHighlightDraft(draft) {
            highlightEditorError = problem
            return false
        }
        let action: Busy = draft.isNew ? .highlightAdd : .highlightUpdate(draft.originalKeyword ?? draft.keyword)
        guard bound, let service, let current = begin(action) else { return false }
        highlightNotice = nil
        highlightError = nil
        highlightEditorError = nil
        defer { finish(current, action) }
        let rule = HighlightRule(
            keyword: draft.keyword,
            name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines),
            color: draft.color.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            enabled: draft.enabled, isRegex: draft.isRegex, isCaseSensitive: draft.isCaseSensitive)
        do {
            let rows: [HighlightRule]
            if let original = draft.originalKeyword {
                rows = try await service.updateHighlightRule(keyword: original, rule: rule)
            } else {
                rows = try await service.addHighlightRule(rule)
            }
            guard current == epoch else { return true }
            applyHighlights(rows)
            highlightEditor = nil
            highlightEditorError = nil
            highlightNotice = L("高亮规则已保存并已回读：当前共 \(rows.count) 条。规则仅作用于客户端渲染层，不改变远端原始输出与复制内容。")
            return true
        } catch {
            guard current == epoch else { return true }
            let failure = P3RequestFailure.classify(error)
            if failure.isUnknown {
                await loadHighlightRules(force: true)
                highlightEditorError = L("保存结果待确认：已重新读取规则列表供核对，未自动重发。请确认后再决定是否再次保存。")
            } else {
                highlightEditorError = failure.message(context: L("保存高亮规则"))
            }
            return false
        }
    }

    func toggleHighlightRule(_ rule: HighlightRule) async {
        guard highlightStatus == .ready, busy == nil else { return }
        let action: Busy = .highlightUpdate(rule.keyword)
        guard bound, let service, let current = begin(action) else { return }
        highlightNotice = nil
        highlightError = nil
        defer { finish(current, action) }
        do {
            let rows = try await service.updateHighlightRule(keyword: rule.keyword,
                                                             rule: rule.with(enabled: !rule.enabled))
            guard current == epoch else { return }
            applyHighlights(rows)
            highlightNotice = L("已\(rule.enabled ? L("停用") : L("启用"))规则「\(rule.name)」，并已回读；终端渲染已更新。")
        } catch {
            guard current == epoch else { return }
            let failure = P3RequestFailure.classify(error)
            if failure.isUnknown {
                await loadHighlightRules(force: true)
                highlightNotice = L("切换启用状态结果待确认：已重新读取规则列表供核对，未自动重发。")
            } else {
                highlightError = failure.message(context: L("切换高亮规则"))
            }
        }
    }

    func beginDeleteHighlightRule(_ rule: HighlightRule) {
        guard highlightStatus == .ready, highlightEditor == nil else { return }
        beginConfirmation(.deleteHighlight(rule.keyword))
    }

    func beginResetHighlightRules() {
        guard highlightStatus == .ready else { return }
        beginConfirmation(.resetHighlight)
    }

    // MARK: - Webhook

    func loadWebhook(force: Bool = false) async {
        guard bound, let service, !webhookLoading else { return }
        if webhookLoaded && !force { return }
        let current = epoch
        webhookLoading = true
        defer { if current == epoch { webhookLoading = false } }
        do {
            let loaded = try await service.webhookConfig()
            guard current == epoch else { return }
            let wasDirty = webhookDirty
            webhook = WebhookConfig(url: loaded.url, events: loaded.events,
                                    secret: nil, revision: loaded.revision, secretConfigured: loaded.secretConfigured)
            savedWebhookSecret = loaded.secret
            webhookSecretConfigured = loaded.secretConfigured ?? !(loaded.secret ?? "").isEmpty
            webhookLoaded = true
            webhookStatus = .ready
            webhookError = nil
            webhookTestNotice = nil
            webhookStatusNotice = nil
            webhookTestRecord = nil
            webhookStatusView = nil
            if !wasDirty {
                webhookURL = loaded.url ?? ""
                webhookEvents = Set(loaded.events)
                webhookSecretInput = ""
                webhookClearSecret = false
            }
            if webhookStatusCapable {
                await refreshWebhookStatus(expectedRevision: loaded.revision, current: current)
            }
        } catch {
            guard current == epoch else { return }
            let classified = P3SectionState.classify(error, subject: L("Webhook 配置"))
            if webhookStatus != .ready { webhookStatus = classified.state }
            webhookError = classified.message
        }
    }

    func setWebhookURL(_ value: String) {
        webhookURL = value
        webhookTestNotice = nil
    }

    func setWebhookEvent(_ id: String, enabled: Bool) {
        if enabled { webhookEvents.insert(id) } else { webhookEvents.remove(id) }
        webhookTestNotice = nil
    }

    func setWebhookSecretInput(_ value: String) {
        webhookSecretInput = value
        webhookTestNotice = nil
    }

    func setWebhookClearSecret(_ value: Bool) {
        webhookClearSecret = value
        webhookTestNotice = nil
    }

    @discardableResult
    func saveWebhook() async -> Bool {
        guard bound, let service, let current = begin(.webhookSave) else { return false }
        webhookNotice = nil
        webhookError = nil
        webhookTestNotice = nil
        defer { finish(current, .webhookSave) }
        guard webhookStatus == .ready else { return false }
        let urlText = webhookURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !urlText.isEmpty {
            guard let components = URLComponents(string: urlText),
                  let scheme = components.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = components.host, !host.isEmpty else {
                webhookError = L("Webhook URL 必须是 http/https 地址。")
                return false
            }
        }
        if webhookClearSecret && !webhookSecretInput.isEmpty {
            webhookError = L("不能同时替换并清除已保存的 Webhook 密钥。")
            return false
        }
        let secret: String?
        if webhookClearSecret {
            secret = nil
        } else if !webhookSecretInput.isEmpty {
            secret = webhookSecretInput
        } else {
            secret = savedWebhookSecret
        }
        // A bound peer keeps the secret itself. Older local routes return
        // the value and expect a full replacement on PUT.
        let peerManagesSecret = webhook?.secretConfigured != nil
        let payload = WebhookConfig(url: urlText.isEmpty ? nil : urlText, events: webhookEvents.sorted(),
                                    secret: secret, revision: webhook?.revision,
                                    retainSecret: peerManagesSecret ? !webhookClearSecret && webhookSecretInput.isEmpty : nil)
        do {
            let saved = try await service.saveWebhookConfig(payload)
            guard current == epoch else { return true }
            let savedSecret = saved.secretConfigured == nil ? (saved.secret ?? secret) : nil
            savedWebhookSecret = savedSecret
            webhookSecretConfigured = saved.secretConfigured ?? !(savedSecret ?? "").isEmpty
            webhook = WebhookConfig(url: saved.url, events: saved.events,
                                    secret: nil, revision: saved.revision, secretConfigured: saved.secretConfigured)
            webhookURL = saved.url ?? ""
            webhookEvents = Set(saved.events)
            webhookSecretInput = ""
            webhookClearSecret = false
            // Results recorded under the previous configuration revision must
            // never be displayed as this configuration's results.
            webhookStatusView = nil
            webhookTestRecord = nil
            webhookStatusNotice = nil
            webhookNotice = L("Webhook 配置已保存并已回读：\(saved.events.count) 个事件，密钥\(webhookSecretConfigured ? L("已保存（不回显）") : L("未设置"))，修订 \(WebhookPresentation.revisionPrefix(saved.revision))。保存只写入配置，不触发投递。")
            return true
        } catch {
            guard current == epoch else { return true }
            let failure = P3RequestFailure.classify(error)
            if (error as? DaemonError)?.code == "webhook_config_changed" {
                await loadWebhook(force: true)
                webhookError = L("Webhook 配置已被其他客户端更改。请核对后重新保存。")
            } else if failure.isUnknown {
                await loadWebhook(force: true)
                webhookNotice = L("保存结果待确认：已重新读取服务端配置供核对，未自动重发；未保存的草稿仍保留。")
            } else {
                webhookError = failure.message(context: L("保存 Webhook 配置"))
            }
            return false
        }
    }

    /// Freeze the saved configuration revision and ask for explicit confirmation
    /// before sending a single synthetic test delivery. No request is sent while
    /// a draft is dirty, the target is unconfigured, or the daemon lacks
    /// `webhook.test`.
    func beginWebhookTest() {
        guard bound, busy == nil, pendingConfirmation == nil else { return }
        guard webhookStatus == .ready else {
            webhookTestNotice = L("尚未读取保存的 Webhook 配置，无法发送测试；请刷新后重试。")
            return
        }
        guard webhookTestCapable else {
            webhookTestNotice = L("当前 daemon 未声明 webhook.test（旧版本），无法发送测试投递；仍可编辑已有配置。")
            return
        }
        guard let snapshot = webhook else {
            webhookTestNotice = L("尚未读取保存的 Webhook 配置，无法发送测试；请刷新后重试。")
            return
        }
        if webhookDirty {
            let target = WebhookPresentation.redactedTarget(snapshot.url)
            webhookTestNotice = L("草稿已修改但尚未保存：测试只使用已保存的目标（\(target)）。请先保存配置，保存后再测试。")
            return
        }
        guard !(snapshot.url ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            webhookTestNotice = L("未配置保存的 Webhook URL，无法发送测试；请填写 URL 并保存后再测试。")
            return
        }
        guard let revision = snapshot.revision, !revision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            webhookTestNotice = L("当前配置缺少修订标识，无法确认测试目标；请刷新后重试。")
            return
        }
        let events = snapshot.events.isEmpty
            ? L("当前未订阅任何事件（不影响测试投递，但业务通知不会发送）")
            : L("当前订阅 \(snapshot.events.count) 个事件（不影响测试投递）")
        let confirmation = L("将向已保存的目标发送一次标识为测试的合成通知（webhook_test），不会伪造真实审批、命令或审计事件，也不会自动重试。\n目标：\(WebhookPresentation.redactedTarget(snapshot.url))\n配置修订：\(WebhookPresentation.revisionPrefix(revision))\n\(events)。测试只验证接收端连通性、签名与格式；结果以接收端实际响应为准。\n若确认期间他端修改了配置，daemon 会拒绝本次测试且不发送，需要重新读取并再次确认。")
        beginConfirmation(.webhookTest(configRevision: revision, confirmation: confirmation))
    }

    private func performWebhookTest(expectedRevision: String, service: any RulesService) async -> Bool {
        guard let current = begin(.webhookTest) else { return false }
        webhookTestNotice = nil
        defer { finish(current, .webhookTest) }
        do {
            let response = try await service.testWebhook(expectedRevision: expectedRevision)
            guard current == epoch else { return false }
            // A late reply for an older configuration or daemon instance never
            // overwrites the current state. When status is available, compare
            // against the daemon's live config revision as well as our snapshot.
            var currentRevision = webhook?.revision
            if webhookStatusCapable {
                let latest = try? await service.webhookStatus()
                guard current == epoch else { return false }
                if let latest { currentRevision = latest.revision }
            }
            if currentRevision != response.revision || webhook?.revision != response.revision {
                webhookTestNotice = L("测试完成时配置已变更：旧结果已忽略，不会覆盖当前配置状态；请核对最新配置后重新确认测试。")
                await loadWebhook(force: true)
                webhookTestNotice = L("测试完成时配置已变更：旧结果已忽略，不会覆盖当前配置状态；请核对最新配置后重新确认测试。")
                return false
            }
            webhookTestRecord = response.delivery
            webhookTestNotice = nil
            if webhookStatusView?.revision == response.revision {
                webhookStatusView = webhookStatusView?.with(lastTest: response.delivery)
            }
            if response.delivery.result != "delivered" {
                await refreshWebhookStatus(expectedRevision: expectedRevision, current: current)
            }
            return true
        } catch {
            guard current == epoch else { return false }
            let failure = P3RequestFailure.classify(error)
            if let daemon = error as? DaemonError, daemon.code == "webhook_config_changed" {
                webhookTestNotice = WebhookPresentation.describeTestFailure(error)
                await loadWebhook(force: true)
                webhookTestNotice = L("配置已被他端更改，本次测试未发送；已重新读取最新配置，请核对后重新确认。")
                return false
            }
            webhookTestNotice = WebhookPresentation.describeTestFailure(error)
            if failure.isUnknown || failure.isUnsupported {
                // Only a read-only status check; never resend POST /webhook/test.
                await refreshWebhookStatus(expectedRevision: expectedRevision, current: current)
            }
            return false
        }
    }

    private func refreshWebhookStatus(expectedRevision: String? = nil, current: UUID) async {
        guard webhookStatusCapable, bound, let service else { return }
        do {
            let status = try await service.webhookStatus()
            guard current == epoch else { return }
            if status.revision != webhook?.revision
                || (expectedRevision.map { status.revision != $0 } ?? false) {
                webhookStatusNotice = L("daemon 返回的状态修订与当前配置不一致，已忽略旧记录；请刷新后再核对。")
                return
            }
            webhookStatusView = status
            webhookTestRecord = status.lastTest
            webhookStatusNotice = nil
        } catch {
            guard current == epoch else { return }
            if webhookStatusNotice == nil {
                webhookStatusNotice = P3RequestFailure.classify(error).message(context: L("读取 Webhook 投递状态"))
            }
        }
    }

    // MARK: - Confirmation

    private func beginConfirmation(_ action: RulesConfirmation.Action) {
        guard bound, busy == nil, pendingConfirmation == nil else { return }
        pendingConfirmation = RulesConfirmation(action: action, epoch: epoch)
    }

    func cancelConfirmation() {
        pendingConfirmation = nil
    }

    @discardableResult
    func confirmWebhookTest(_ plan: RulesConfirmation) -> Task<Bool, Never>? {
        confirmRuleChange(plan, in: .webhook)
    }

    // Match the exact operation before the sheet's dismissal can clear its binding.
    @discardableResult
    func confirmRuleChange(_ plan: RulesConfirmation, in section: RulesConfirmation.Section) -> Task<Bool, Never>? {
        guard plan.section == section, busy == nil, pendingConfirmation == plan, plan.epoch == epoch else { return nil }
        pendingConfirmation = nil
        return Task {
            guard plan.epoch == epoch, pendingConfirmation == nil else { return false }
            return await performConfirmed(plan)
        }
    }

    @discardableResult
    func confirmPending() async -> Bool {
        guard busy == nil, let plan = pendingConfirmation else { return false }
        pendingConfirmation = nil
        return await performConfirmed(plan)
    }

    private func performConfirmed(_ plan: RulesConfirmation) async -> Bool {
        guard busy == nil else { return false }
        guard plan.epoch == epoch else {
            setError(for: plan.action, L("daemon 实例已变化，旧确认已失效，未发送请求。请刷新后重新选择。"))
            return false
        }
        guard bound, let service else {
            setError(for: plan.action, L("daemon 未连接，未发送请求。"))
            return false
        }
        switch plan.action {
        case .resetAlgo:
            guard algoStatus == .ready else {
                setError(for: plan.action, L("当前无法使用 SSH 算法偏好接口，未发送请求。"))
                return false
            }
            return await performResetAlgo(service: service)
        case .deleteRedact(let pattern):
            guard redactRules.contains(where: { $0.pattern == pattern }) else {
                setError(for: plan.action, L("脱敏规则列表已变化（目标不存在），旧确认已失效，未发送请求。请刷新后再试。"))
                return false
            }
            return await performDeleteRedact(pattern, service: service)
        case .resetRedact:
            guard redactStatus == .ready else {
                setError(for: plan.action, L("当前无法使用脱敏规则接口，未发送请求。"))
                return false
            }
            return await performResetRedact(service: service)
        case .deleteHighlight(let keyword):
            guard highlightRules.contains(where: { $0.keyword == keyword }) else {
                setError(for: plan.action, L("高亮规则列表已变化（目标不存在），旧确认已失效，未发送请求。请刷新后再试。"))
                return false
            }
            return await performDeleteHighlight(keyword, service: service)
        case .resetHighlight:
            guard highlightStatus == .ready else {
                setError(for: plan.action, L("当前无法使用高亮规则接口，未发送请求。"))
                return false
            }
            return await performResetHighlight(service: service)
        case .webhookTest(let configRevision, _):
            guard webhookStatus == .ready, webhookTestCapable, !webhookDirty,
                  let snapshot = webhook, snapshot.revision == configRevision,
                  !(snapshot.url ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                webhookTestNotice = L("确认后配置或实例已变化，本次测试未发送；请刷新并重新确认。")
                return false
            }
            return await performWebhookTest(expectedRevision: configRevision, service: service)
        }
    }

    private func setError(for action: RulesConfirmation.Action, _ message: String) {
        switch action {
        case .resetAlgo: algoError = message
        case .deleteRedact, .resetRedact: redactError = message
        case .deleteHighlight, .resetHighlight: highlightError = message
        case .webhookTest: webhookTestNotice = message
        }
    }

    private func performResetAlgo(service: any RulesService) async -> Bool {
        guard let current = begin(.algoReset) else { return false }
        algoNotice = nil
        algoError = nil
        defer { finish(current, .algoReset) }
        do {
            let response = try await service.resetAlgoPrefs()
            guard current == epoch else { return true }
            algoState = response
            algoDraft = response.prefs
            algoDirty = false
            algoNotice = L("已恢复默认算法偏好并已回读；仅影响之后建立的 SSH 连接，现有会话不受影响。")
            return true
        } catch {
            guard current == epoch else { return true }
            let failure = P3RequestFailure.classify(error)
            if failure.isUnknown {
                await loadAlgo(force: true)
                algoNotice = L("恢复默认结果待确认：已重新读取算法偏好供核对，未自动重发。")
            } else {
                algoError = failure.message(context: L("恢复默认算法偏好"))
            }
            return true
        }
    }

    private func performDeleteRedact(_ pattern: String, service: any RulesService) async -> Bool {
        let action: Busy = .redactDelete(pattern)
        guard let current = begin(action) else { return false }
        redactNotice = nil
        redactError = nil
        defer { finish(current, action) }
        do {
            let rows = try await service.deleteRedactRule(pattern: pattern)
            guard current == epoch else { return true }
            redactRules = rows
            redactLoaded = true
            redactNotice = L("已删除脱敏规则并已回读：当前共 \(rows.count) 条规则。") + (rows.isEmpty ? L("规则集为空，敏感内容将不会被脱敏！") : "")
            return true
        } catch {
            guard current == epoch else { return true }
            let failure = P3RequestFailure.classify(error)
            if failure.isUnknown {
                await loadRedactRules(force: true)
                redactNotice = L("删除结果待确认：已重新读取规则列表供核对，未自动重发。")
            } else {
                redactError = failure.message(context: L("删除脱敏规则"))
                if failure.daemonMessage.lowercased().contains("no rule matches")
                    || failure.isUnsupported {
                    await loadRedactRules(force: true)
                }
            }
            return true
        }
    }

    private func performResetRedact(service: any RulesService) async -> Bool {
        guard let current = begin(.redactReset) else { return false }
        redactNotice = nil
        redactError = nil
        defer { finish(current, .redactReset) }
        do {
            let rows = try await service.resetRedactRules()
            guard current == epoch else { return true }
            redactRules = rows
            redactLoaded = true
            redactNotice = L("已恢复内置脱敏规则并已回读：当前共 \(rows.count) 条规则。")
            return true
        } catch {
            guard current == epoch else { return true }
            let failure = P3RequestFailure.classify(error)
            if failure.isUnknown {
                await loadRedactRules(force: true)
                redactNotice = L("恢复默认结果待确认：已重新读取规则列表供核对，未自动重发。")
            } else {
                redactError = failure.message(context: L("恢复默认脱敏规则"))
            }
            return true
        }
    }

    private func performDeleteHighlight(_ keyword: String, service: any RulesService) async -> Bool {
        let action: Busy = .highlightDelete(keyword)
        guard let current = begin(action) else { return false }
        highlightNotice = nil
        highlightError = nil
        defer { finish(current, action) }
        do {
            let rows = try await service.deleteHighlightRule(keyword: keyword)
            guard current == epoch else { return true }
            applyHighlights(rows)
            highlightNotice = L("已删除高亮规则并已回读：当前共 \(rows.count) 条规则；终端渲染已更新。")
            return true
        } catch {
            guard current == epoch else { return true }
            let failure = P3RequestFailure.classify(error)
            if failure.isUnknown {
                await loadHighlightRules(force: true)
                highlightNotice = L("删除结果待确认：已重新读取规则列表供核对，未自动重发。")
            } else {
                highlightError = failure.message(context: L("删除高亮规则"))
                if failure.isUnsupported { await loadHighlightRules(force: true) }
            }
            return true
        }
    }

    private func performResetHighlight(service: any RulesService) async -> Bool {
        guard let current = begin(.highlightReset) else { return false }
        highlightNotice = nil
        highlightError = nil
        defer { finish(current, .highlightReset) }
        do {
            let rows = try await service.resetHighlightRules()
            guard current == epoch else { return true }
            applyHighlights(rows)
            highlightNotice = L("已恢复内置高亮规则并已回读：当前共 \(rows.count) 条规则；终端渲染已更新。")
            return true
        } catch {
            guard current == epoch else { return true }
            let failure = P3RequestFailure.classify(error)
            if failure.isUnknown {
                await loadHighlightRules(force: true)
                highlightNotice = L("恢复默认结果待确认：已重新读取规则列表供核对，未自动重发。")
            } else {
                highlightError = failure.message(context: L("恢复默认高亮规则"))
            }
            return true
        }
    }

    // MARK: - Helpers

    private func begin(_ action: Busy) -> UUID? {
        guard busy == nil else { return nil }
        busy = action
        return epoch
    }

    private func finish(_ started: UUID, _ action: Busy) {
        guard started == epoch else { return }
        if busy == action { busy = nil }
    }
}
