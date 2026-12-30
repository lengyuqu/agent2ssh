import SwiftUI

struct GateControlPopover: View {
    let workspace: Workspace
    let paused: Bool
    @Binding var isPresented: Bool
    @State private var reason = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Label(paused ? L("执行已暂停") : L("允许执行"),
                  systemImage: paused ? "pause.circle" : "play.circle")
                .font(.headline)
            Text(paused ? L("恢复后，新的请求将继续遵循当前执行策略。")
                 : L("暂停将阻止受执行开关管控的新请求。"))
                .font(.callout).foregroundStyle(.secondary)
            if let currentReason = workspace.gate?.reason { Text(currentReason).textSelection(.enabled) }
            TextField(L("原因（可选）"), text: $reason)
                .accessibilityIdentifier("gate-reason")
            HStack {
                Button(L("取消"), role: .cancel) { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(paused ? L("恢复执行") : L("暂停执行")) {
                    let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
                    workspace.setGate(paused: !paused, reason: trimmed.isEmpty ? nil : trimmed)
                    isPresented = false
                }
                .buttonStyle(.borderedProminent)
                .disabled(!workspace.available || workspace.gate == nil || workspace.gateChanging)
                .accessibilityIdentifier(paused ? "gate-resume" : "gate-pause")
            }
        }
        .padding(15).frame(width: 295)
    }
}

struct ApprovalDecisionBanner: View {
    let entry: ApprovalDecisionFeedback.Entry
    let open: () -> Void

    var body: some View {
        let request = L("请求 ID \(entry.origin.requestID)")
        let source = L("来源工具：\(entry.origin.source ?? L("未记录"))")
        let referenceSummary = L("\(request) · \(source)")
        HStack(alignment: .top, spacing: 6) {
            let status = WorkbenchStatus(decision: entry.outcome)
            Image(systemName: status.symbol)
                .font(.system(size: 12))
                .foregroundStyle(status.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.heading).fontWeight(.medium).lineLimit(2)
                    .accessibilityIdentifier("approval-decision-feedback-heading")
                Text(entry.origin.title).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("approval-decision-feedback-origin")
                Text(referenceSummary).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("approval-decision-feedback-request")
                if let note = entry.statusNote {
                    Text(note).lineLimit(2).foregroundStyle(.secondary)
                }
            }
            .help([entry.heading, entry.origin.title, request, source, entry.statusNote, entry.detail]
                .compactMap { $0 }.joined(separator: "\n"))
            Spacer(minLength: 4)
            AgentReferenceButton(reference: entry.origin.reference,
                                 identifier: "approval-decision-feedback-copy-reference")
            Button(action: open) {
                ViewThatFits(in: .horizontal) {
                    Text(L("查看审批记录")).fixedSize()
                    Image(systemName: "list.bullet.rectangle")
                }
            }
            .buttonStyle(.borderless)
            .help(L("查看审批记录"))
            .accessibilityLabel(L("查看审批记录"))
            .accessibilityHint(request)
            .accessibilityIdentifier("approval-decision-feedback-open")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approval-decision-feedback")
    }
}

struct ApprovalPanel: View {
    let workspace: Workspace
    var layout: LayoutPreferences? = nil
    /// Opens the audit page pre-filtered to the request's host and source. The
    /// approval does not claim a result; this is how the user goes to look.
    var openAudit: ((AuditPrefill) -> Void)? = nil
    var onFold: (() -> Void)? = nil
    var localNavigation: AnyView? = nil
    var embeddedInInspector = false
    var inspectorTabVisible = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var decisionReview = ApprovalNotificationReview()
    @State private var decisionTask: Task<Void, Never>?
    @State private var keyboardReview: Approval?
    @State private var selectedApprovalID: String?
    @FocusState private var approvalListFocused: Bool
    @State private var rewritePlan: ApprovalRewritePlan?
    @State private var resolvedExpanded = false
    @State private var gateMenu = false
    /// Display-only filter. It never changes the pending count the badge shows,
    /// and a batch acts only on what it lets through.
    @State private var filter = ApprovalFilter()
    @State private var filtering = false
    @State private var batchPlan: ApprovalBatchPlan?
    @State private var batch = ApprovalBatchModel()
    /// Which view of the decided records is showing. "最近" is the old
    /// most-recent-25 list; "今日" is the whole of today's intake. Both are
    /// read-only history — neither can decide anything.
    @State private var historyScope = HistoryScope.recent
    @State private var locatePresentation: LocateRequest?
    @State private var filterBeforeReveal: ApprovalFilter?
    /// The posture change waiting for the user's answer, if any.
    @State private var modeConfirmation = ApprovalModeConfirmationModel()
    @State private var feedbackPanelID = UUID()

    @ViewBuilder private var privilegeInbox: some View {
        let model = workspace.credentials.privilege
        if let notice = model.notice {
            Label(notice, systemImage: "exclamationmark.circle")
                .font(.caption).foregroundStyle(.orange)
                .accessibilityIdentifier("privilege-binding-notice")
        }
        if let scope = workspace.privilegeTaskScope, let adapter = workspace.privilegeTaskAdapter,
           model.scope == scope {
            if !model.isCurrent {
                Text(L("正在核对托管任务，暂不可提交审批或验证。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("privilege-snapshot-unavailable")
            }
            ForEach(model.inbox) { row in
                PrivilegeTaskCard(row: row, scope: scope, model: model, adapter: adapter) {
                    workspace.privilegeTaskScope == scope && workspace.privilegeTaskAdapter === adapter
                }
                .id("privilege-" + row.id)
            }
        }
    }

    private var density: LayoutDensity { layout?.mode.density ?? .regular }

    private var remoteFeedbackContext: ApprovalFeedbackContext? {
        guard workspace.remoteServiceName != nil else { return nil }
        return workspace.approvalFeedbackContext(page: feedbackPanelID.uuidString)
    }

    enum HistoryScope: String, CaseIterable, Identifiable {
        case recent
        case today
        var id: String { rawValue }
        var title: String {
            switch self {
            case .recent: L("最近处理")
            case .today: L("今日")
            }
        }
    }

    /// What the filter lets through. The badge keeps using
    /// `workspace.approvals.count`, so a filter can never make the window claim
    /// there are fewer pending requests than there are.
    private var filtered: [Approval] {
        let pending = workspace.approvals
        let search: ApprovalInboxSearch
        if filterBeforeReveal != nil, let id = locatePresentation?.approvalID {
            search = .requestID(id)
        } else {
            search = ApprovalInboxSearch(filter.search, pending: pending)
        }
        return pending.filter { filter.matchesInbox($0, search: search) }
    }

    private struct BindingScope: Equatable {
        let service: String?
        let instance: UUID
        let revision: UUID?
        let isPresented: Bool
    }

    private var bindingScope: BindingScope {
        BindingScope(service: workspace.remoteServiceName, instance: workspace.instanceToken,
                     revision: workspace.hostRevision, isPresented: workspace.isPresentedService)
    }

    private var risks: [String] {
        Array(Set(workspace.approvals.map(\.riskLevel))).sorted()
    }

    private var sources: [String] {
        Array(Set(workspace.approvals.compactMap { $0.context?.source })).sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                if embeddedInInspector {
                    Label {
                        WorkbenchPreviewText(value: workspace.remoteServiceName ?? L("本机"))
                    } icon: {
                        Image(systemName: "server.rack").accessibilityHidden(true)
                    }
                    .font(.caption.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Label(L("待审批"), systemImage: "checkmark.shield").font(.headline)
                    Text(workspace.approvals.count.formatted())
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                        .accessibilityLabel(L("待审批数量"))
                        .accessibilityIdentifier("approval-count")
                }
                if !filter.isEmpty {
                    Text(L("匹配 \(filtered.count)"))
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .accessibilityIdentifier("approval-match-count")
                }
                if !embeddedInInspector { Spacer(minLength: 0) }
                Button {
                    batchPlan = nil
                    filtering.toggle()
                } label: {
                    Image(systemName: filter.isEmpty ? "line.3.horizontal.decrease.circle"
                                                     : "line.3.horizontal.decrease.circle.fill")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(L("筛选审批"))
                .help(filter.isEmpty ? L("筛选审批") : L("筛选生效中：\(filter.summary)"))
                .accessibilityIdentifier("approval-filter-toggle")
                if !embeddedInInspector {
                    RegionFoldButton(region: .review, shown: true) {
                        if let onFold { onFold() }
                        if workspace.remoteServiceName == nil { layout?.set(.review, shown: false) }
                    }
                }
            }
            .padding(.horizontal, density == .compact ? 8 : 12)
            .padding(.vertical, 6)
            if workspace.remoteServiceName == nil {
                localNavigation
            }
            if workspace.remoteServiceName == nil { approvalModeBar }
            if let notice = modeConfirmation.notice {
                Label(notice, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12).padding(.bottom, 5)
                    .accessibilityIdentifier("approval-mode-plan-expired")
            }
            gateBar
            Divider()
            if let context = remoteFeedbackContext,
               let entry = workspace.approvalFeedback.visible(in: context), entry.outcome == .accepted {
                ApprovalDecisionBanner(entry: entry) { workspace.locateApprovalFeedback(entry) }
                    .font(.caption).padding(.horizontal, 11).padding(.vertical, 5)
            }
            searchBar
            if filtering { filterBar }
            if let id = locatePresentation?.approvalID {
                Label(filterBeforeReveal == nil ? L("已定位请求 \(id)")
                      : L("已定位筛选范围外的请求 \(id)"), systemImage: "scope")
                    .font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .help(L("请求 ID \(id)"))
                    .padding(.horizontal, 12).padding(.bottom, 4)
                    .accessibilityIdentifier("approval-locate-result")
            }
            if !filtered.isEmpty { keyboardListFocus }
            if let plan = batchPlan {
                batchConfirm(plan)
            } else if !batch.outcomes.isEmpty, let report = batch.report {
                batchResult(report)
            }
            if let snapshot = workspace.review.approvalTime, !workspace.eventStreamOnline {
                Label(L("快照 \(snapshot.formatted(date: .omitted, time: .standard))"), systemImage: "clock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .accessibilityIdentifier("approval-snapshot")
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(workspace.approvalFeedback.issues) { entry in
                        decisionIssue(entry)
                    }
                    privilegeInbox
                    if workspace.approvals.isEmpty
                        && (workspace.privilegeTaskScope == nil || workspace.credentials.privilege.inbox.isEmpty) {
                        Text(workspace.review.approvalTime == nil ? L("正在等待审批列表…") : L("没有待审批的请求"))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(filtered) { request in
                        card(request, status: "pending")
                            .id(request.id)
                            .background(revealHighlight(request.id))
                    }
                    if !workspace.approvals.isEmpty && filtered.isEmpty {
                        Text(L("没有匹配的待审批请求。清除筛选可看到全部 \(workspace.approvals.count) 项。"))
                            .font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("approval-no-match")
                    }
                    history
                    }.padding(density == .compact ? 8 : 12)
                }
                .task(id: workspace.credentials.privilege.locateTicket) {
                    guard let id = workspace.credentials.privilege.locatedTask else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo("privilege-" + id, anchor: .center)
                }
                .onChange(of: selectedApprovalID) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .center) }
                }
                .task(id: locatePresentation?.id) {
                    guard let locate = locatePresentation, let id = locate.approvalID else { return }
                    let scope = bindingScope
                    do {
                        try await Task.sleep(for: .milliseconds(30))
                        guard locatePresentation == locate, bindingScope == scope, inspectorTabVisible else { return }
                        withTransaction(WorkbenchLocateScroll.transaction(reduceMotion: reduceMotion)) {
                            proxy.scrollTo(id, anchor: .center)
                        }
                        try await Task.sleep(for: .seconds(2.5))
                        guard locatePresentation == locate, bindingScope == scope else { return }
                        clearLocatePresentation()
                    } catch {}
                }
            }
            // A container: applied to a plain scroll view the id propagates to
            // every card and control inside it.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("approvals")
        }
        .frame(maxHeight: .infinity)
        .disabled(!inspectorTabVisible)
        // Entering `full` is the one posture change that needs an answer. Cancel is
        // the default action, so Escape and the highlighted button both do nothing.
        .confirmationDialog(L("切换到「完全放行审批」？"),
                            isPresented: Binding(get: { modeConfirmation.pending != nil },
                                                 set: { if !$0 { modeConfirmation.cancel() } }),
                            presenting: modeConfirmation.pending) { plan in
            Button(L("切换到完全放行"), role: .destructive) {
                let frozen = modeConfirmation.consume() ?? plan
                Task { @MainActor in
                    let outcome = await workspace.confirmApprovalMode(frozen)
                    modeConfirmation.report(outcome)
                }
            }
            .accessibilityIdentifier("approval-mode-confirm-full")
            Button(L("取消"), role: .cancel) { modeConfirmation.cancel() }
                .accessibilityIdentifier("approval-mode-cancel-full")
        } message: { _ in
            Text(L("之后的命令请求将不再弹出审批卡片。\n\n仍然生效：已阻止的命令规则、执行门禁暂停、执行限额、审计记录。\n\n切换不会替你处理已经存在的 \(workspace.approvals.count) 条待审批请求，它们仍然需要单独决定。"))
        }
        .sheet(item: Binding(get: { decisionReview.plan },
                             set: { if $0 == nil { decisionReview.cancel() } })) { plan in
            ApprovalNotificationConfirmation(plan: plan, serviceName: plan.serviceName, confirm: {
                let parent = NSApp.keyWindow?.sheetParent ?? NSApp.keyWindow
                decisionTask = Task {
                    do {
                        try await decisionReview.confirm(plan.id) {
                            try await workspace.confirmApprovalReview($0) { parent?.isVisible == true }
                        }
                    } catch where !Task.isCancelled {
                        workspace.noteError(error.localizedDescription)
                    } catch {}
                }
            }, cancel: decisionReview.cancel)
        }
        .sheet(item: $keyboardReview) { request in
            VStack(alignment: .leading, spacing: 12) {
                Text(L("复核审批请求")).font(.headline)
                LabeledContent(L("来源服务"), value: workspace.remoteServiceName ?? L("本机"))
                ApprovalReviewDetails(request: request, commandID: "approval-keyboard-review-command")
                HStack {
                    Spacer()
                    Button(L("关闭")) { keyboardReview = nil }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("approval-keyboard-review-close")
                }
            }
            .padding(20)
            .frame(minWidth: 390, idealWidth: 470)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("approval-keyboard-review")
        }
        .sheet(item: $rewritePlan) { plan in
            ApprovalRewriteEditor(workspace: workspace, plan: plan) { rewritePlan = nil }
        }
        .onChange(of: filtered.map(\.id)) { _, ids in
            if let selectedApprovalID, !ids.contains(selectedApprovalID) {
                self.selectedApprovalID = nil
            }
        }
        .onChange(of: inspectorTabVisible) { _, visible in
            if !visible {
                approvalListFocused = false
                batchPlan = nil
                clearLocatePresentation()
            }
        }
        .onChange(of: bindingScope) { _, _ in
            clearApprovalReview()
            clearLocatePresentation()
            batchPlan = nil
            gateMenu = false
            modeConfirmation.instanceDidChange()
        }
        .onChange(of: remoteFeedbackContext, initial: true) { _, context in
            if let context { workspace.approvalFeedback.updateContext(context) }
        }
        .onDisappear {
            clearApprovalReview()
            clearLocatePresentation()
            batchPlan = nil
            if let context = remoteFeedbackContext { workspace.approvalFeedback.leaveContext(context) }
        }
        .onChange(of: inspectorTabVisible ? workspace.locateRequest : nil, initial: true) { _, request in
            guard let request else { return }
            reveal(request)
        }
    }

    // On macOS the physical Backspace key reports U+007F. SwiftUI's
    // KeyEquivalent.delete also matches U+0008 on some keyboard paths.
    private static let backwardDelete = KeyEquivalent("\u{7f}")

    private var keyboardListFocus: some View {
        Button {
            selectedApprovalID = selectedApprovalID ?? filtered.first?.id
            approvalListFocused = true
        } label: {
            Label(L("↑↓ 选择 · ↵ 复核 · ⌘↵ 批准 · ⌫ 拒绝"), systemImage: "keyboard")
                .font(.caption2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.borderless)
        .focusable(inspectorTabVisible)
        .focused($approvalListFocused)
        .onChange(of: approvalListFocused) { _, focused in
            if focused, selectedApprovalID == nil { selectedApprovalID = filtered.first?.id }
        }
        .onKeyPress(keys: [.upArrow, .downArrow, .return, .delete, Self.backwardDelete],
                    phases: [.down, .repeat]) {
            handleListKey($0)
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
        .accessibilityIdentifier("approval-keyboard-list")
    }

    private func handleListKey(_ press: KeyPress) -> KeyPress.Result {
        guard inspectorTabVisible, approvalListFocused,
              let window = NSApp.keyWindow, window.attachedSheet == nil,
              NSApp.modalWindow == nil, !gateMenu, modeConfirmation.pending == nil,
              batchPlan == nil, !batch.running, rewritePlan == nil, keyboardReview == nil,
              decisionReview.plan == nil, !decisionReview.loading, !decisionReview.submitting,
              !(window.firstResponder is NSTextView), !(window.firstResponder is NSTextField),
              !(window.firstResponder is TerminalInputView),
              !NativeKeyboardInput.hasMarkedText(window.firstResponder) else { return .ignored }
        let modifiers = press.modifiers.intersection([.command, .control, .option, .shift])
        let rows = filtered
        if modifiers.isEmpty, press.key == .upArrow || press.key == .downArrow {
            selectedApprovalID = Self.adjacentApprovalID(selectedApprovalID, in: rows.map(\.id),
                                                        direction: press.key == .upArrow ? -1 : 1)
            return .handled
        }
        guard press.phase == .down, let request = rows.first(where: { $0.id == selectedApprovalID }) else {
            return .ignored
        }
        if press.key == .return, modifiers.isEmpty {
            keyboardReview = request
        } else if press.key == .return, modifiers == .command {
            decide(request, .approve)
        } else if (press.key == .delete || press.key == Self.backwardDelete), modifiers.isEmpty {
            decide(request, .reject)
        } else {
            return .ignored
        }
        return .handled
    }

    static func adjacentApprovalID(_ selected: String?, in ids: [String], direction: Int) -> String? {
        guard let index = ids.firstIndex(where: { $0 == selected }) else { return ids.first }
        return ids[min(ids.count - 1, max(0, index + direction))]
    }

    private func clearApprovalReview() {
        decisionReview.cancel()
        decisionTask?.cancel()
        decisionTask = nil
        selectedApprovalID = nil
        keyboardReview = nil
        rewritePlan = nil
    }

    /// Extend the locate outline past the card so its filled background cannot cover it.
    @ViewBuilder private func revealHighlight(_ id: String) -> some View {
        if locatePresentation?.approvalID == id {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(NativeAppColors.accent, lineWidth: 2)
                .padding(-2)
                .accessibilityIdentifier("approval-revealed-\(id)")
        }
    }

    static func shouldConsumeLocate(_ request: LocateRequest) -> Bool {
        request.approvalID != nil
    }

    static func resolveDecidedScope(id: String, resolved: [Approval],
                                    digest: ApprovalDayDigest,
                                    current: HistoryScope = .recent) -> HistoryScope? {
        if current == .today, digest.decided.contains(where: { $0.id == id }) {
            return .today
        }
        if resolved.prefix(25).contains(where: { $0.id == id }) {
            return .recent
        }
        if digest.decided.contains(where: { $0.id == id }) {
            return .today
        }
        return nil
    }

    /// A hidden pending row gets a temporary exact-ID scope. History opens at
    /// the scope that actually contains the requested ID.
    private func reveal(_ request: LocateRequest) {
        guard let id = request.approvalID else { return }
        guard workspace.isPresentedService,
              request.revision == nil || request.revision == workspace.hostRevision else {
            workspace.finishLocate(.staleInstance)
            return
        }
        clearLocatePresentation()
        let pendingMatch = workspace.approvals.contains { $0.id == id }
        let decidedMatch = workspace.review.resolved.contains { $0.id == id }
        guard pendingMatch || decidedMatch else {
            workspace.finishLocate(.gone)
            return
        }
        if pendingMatch {
            if !filtered.contains(where: { $0.id == id }) {
                filterBeforeReveal = filter
                filter = ApprovalFilter(search: id)
            }
        } else {
            let digest = workspace.review.digest()
            guard let targetScope = Self.resolveDecidedScope(
                id: id, resolved: workspace.review.resolved,
                digest: digest, current: historyScope) else {
                workspace.finishLocate(.notVisible)
                return
            }
            historyScope = targetScope
            if targetScope == .recent { resolvedExpanded = true }
        }
        batchPlan = nil
        locatePresentation = request
        workspace.finishLocate(filterBeforeReveal == nil ? .revealed : .revealedAfterClearingFilter)
    }

    private func clearLocatePresentation() {
        if let prior = filterBeforeReveal { filter = prior }
        filterBeforeReveal = nil
        locatePresentation = nil
    }

    // MARK: - Filter

    // MARK: - Approval posture (PM11)

    /// The posture control, in the sidebar next to the gate.
    ///
    /// It reads and writes `workspace.approvalMode`, the same property the settings
    /// page uses, so the two entries cannot drift. It is deliberately *below* the
    /// pending list's header and visually separate from it: a posture is a
    /// workspace setting, not a decision about the cards underneath.
    @ViewBuilder private var approvalModeBar: some View {
        let state = workspace.approvalMode
        if !workspace.supports(.approvalMode) {
            // An older daemon: say which feature is missing and leave everything
            // else on this panel untouched.
            Label(L("此 daemon 不支持切换审批模式"), systemImage: "questionmark.circle")
                .font(.caption2).foregroundStyle(.secondary)
                .padding(.horizontal, 12).padding(.bottom, 5)
                .accessibilityIdentifier("approval-mode-unsupported")
        } else {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Image(systemName: state.mode?.symbol ?? "questionmark.circle")
                        .font(.caption)
                        .foregroundStyle(state.showsFullWarning ? .orange : .secondary)
                    Text(L("审批模式"))
                        .font(.caption.weight(.medium))
                    Spacer(minLength: 4)
                    if state.writing {
                        ProgressView().controlSize(.mini)
                        Text(workspace.approvalModeTarget?.title ?? L("切换中"))
                            .font(.caption2).foregroundStyle(.secondary)
                    } else {
                        Text(state.displayTitle)
                            .font(.caption)
                            .foregroundStyle(state.showsFullWarning ? .orange : .primary)
                            .accessibilityIdentifier("approval-mode-current")
                    }
                }
                // Three explicit buttons rather than a Picker: entering `full` has
                // to be its own confirmable action, and a picker would make it a
                // single silent selection.
                HStack(spacing: 5) {
                    ForEach(ApprovalMode.allCases) { candidate in
                        modeButton(candidate)
                    }
                    Spacer(minLength: 0)
                    if state.uncertain {
                        Button(L("核对")) {
                            Task { await workspace.refreshApprovalMode() }
                        }
                        .buttonStyle(.link).font(.caption2)
                        .accessibilityIdentifier("approval-mode-recheck")
                    } else {
                        Button {
                            Task { await workspace.refreshApprovalMode() }
                        } label: {
                            Image(systemName: "arrow.clockwise").font(.caption2)
                        }
                        .buttonStyle(.borderless)
                        .help(L("重新读取审批模式"))
                        .accessibilityIdentifier("approval-mode-refresh")
                    }
                }
                if state.showsFullWarning {
                    Text(ApprovalMode.full.summary)
                        .font(.caption2).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("approval-mode-warning")
                }
                if let error = state.error {
                    Text(error).font(.caption2).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("approval-mode-error")
                }
            }
            .padding(.horizontal, 12).padding(.bottom, 6)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("approval-mode-bar")
        }
    }

    private func modeButton(_ candidate: ApprovalMode) -> some View {
        let state = workspace.approvalMode
        let isCurrent = state.mode == candidate
        let busy = state.writing
        return Button {
            requestMode(candidate)
        } label: {
            Text(candidate.title)
                .font(.caption2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(isCurrent ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(isCurrent ? Color.accentColor.opacity(0.7) : .clear,
                                  lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(busy || isCurrent || !workspace.available || !state.isKnown)
        .help(candidate.detail)
        .accessibilityLabel(L("切换到\(candidate.title)"))
        .accessibilityIdentifier("approval-mode-\(candidate.rawValue)")
    }

    /// Ask for a posture change, confirming `full`.
    private func requestMode(_ target: ApprovalMode) {
        let current = workspace.approvalMode.mode ?? .ask
        if current.requiresConfirmation(to: target) {
            guard let plan = workspace.makeApprovalModePlan(for: target) else { return }
            modeConfirmation.present(plan)
        } else {
            modeConfirmation.clearNotice()
            Task { await workspace.setApprovalMode(target) }
        }
    }

    /// Decided history. Two scopes because they answer different questions and
    /// only one of them can be honest about a day: the "最近" list is whatever
    /// the snapshot holds, newest first, while "今日" counts the whole of today's
    /// intake with its own scope stated. Neither is a decision-time statistic —
    /// the contract has no general decision timestamp, so neither claims one.
    @ViewBuilder private var history: some View {
        let digest = workspace.review.digest()
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Picker("", selection: $historyScope) {
                    ForEach(HistoryScope.allCases) { scope in
                        Text(scope == .today && digest.decidedCount > 0
                             ? L("\(scope.title)（\(digest.decidedCount)）") : scope.title)
                            .tag(scope)
                    }
                }
                .pickerStyle(.segmented).labelsHidden().font(.caption)
                .frame(maxWidth: 210)
                .accessibilityIdentifier("approval-history-scope")
                Spacer(minLength: 0)
                if historyScope == .recent, !workspace.review.resolved.isEmpty {
                    Text(L("最近 \(min(25, workspace.review.resolved.count)) 条"))
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityIdentifier("approval-history-count")
                }
            }
            switch historyScope {
            case .recent:
                if workspace.review.resolved.isEmpty {
                    Text(L("还没有已处理的审批。")).font(.caption).foregroundStyle(.secondary)
                } else {
                    DisclosureGroup(L("最近处理"), isExpanded: $resolvedExpanded) {
                        ForEach(workspace.review.resolved.prefix(25)) { request in
                            card(request, status: workspace.review.status(of: request))
                                .padding(.top, 7)
                                .id(request.id)
                                .background(revealHighlight(request.id))
                        }
                    }.accessibilityIdentifier("resolved-approvals")
                }
            case .today:
                Text(digest.title).font(.caption.weight(.semibold))
                    .accessibilityIdentifier("approval-today-title")
                Text(digest.note)
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("approval-today-note")
                if digest.decided.isEmpty {
                    Text(L("今日还没有已处理的审批。"))
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("approval-today-empty")
                } else {
                    // Every decided row of the day, not a prefix: the count in
                    // the heading and the rows below it must be the same set.
                    ForEach(digest.decided) { request in
                        card(request, status: request.status)
                            .padding(.top, 7)
                            .id(request.id)
                            .background(revealHighlight(request.id))
                    }
                    .accessibilityIdentifier("approval-today-rows")
                }
                if !digest.pending.isEmpty {
                    Text(L("今日收到、仍在待办 \(digest.pending.count) 项。"))
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityIdentifier("approval-today-pending")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approval-history")
    }

    private func setFilter(_ value: ApprovalFilter) {
        batchPlan = nil
        clearLocatePresentation()
        filter = value
    }

    private func filterField(_ field: WritableKeyPath<ApprovalFilter, String>) -> Binding<String> {
        Binding(get: { filter[keyPath: field] }, set: { value in
            var next = filterBeforeReveal ?? filter
            next[keyPath: field] = value
            setFilter(next)
        })
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            TextField(L("搜索请求 ID 或关键词"), text: filterField(\.search))
                .textFieldStyle(.roundedBorder).font(.caption)
                .accessibilityIdentifier("approval-search")
            if !filter.search.isEmpty {
                Button {
                    filterField(\.search).wrappedValue = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless).font(.caption)
                .accessibilityLabel(L("清除搜索"))
                .help(L("清除搜索"))
                .accessibilityIdentifier("approval-search-clear")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
    }

    private var filterBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Picker("", selection: filterField(\.host)) {
                    Text(L("全部主机")).tag("")
                    ForEach(Array(Set(workspace.approvals.map(\.host))).sorted(), id: \.self) {
                        Text($0).tag($0)
                    }
                }
                .labelsHidden().font(.caption)
                .accessibilityIdentifier("approval-filter-host")
                Picker("", selection: filterField(\.risk)) {
                    Text(L("全部风险")).tag("")
                    ForEach(risks, id: \.self) { Text(ReviewLabels.risk($0)).tag($0) }
                }
                .labelsHidden().font(.caption)
                .accessibilityIdentifier("approval-filter-risk")
                Picker("", selection: filterField(\.source)) {
                    Text(L("全部来源")).tag("")
                    ForEach(sources, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden().font(.caption)
                .accessibilityIdentifier("approval-filter-source")
            }
            if embeddedInInspector {
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        batchFilterAction
                        clearFilters
                    }
                    filterSummary
                }
            } else {
                HStack(spacing: 6) {
                    batchFilterAction
                    clearFilters
                    Spacer()
                    filterSummary
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.quinary)
    }

    @ViewBuilder private var clearFilters: some View {
        if !filter.isEmpty {
            Button(L("清除")) { setFilter(ApprovalFilter()) }
                .buttonStyle(.link).font(.caption)
                .accessibilityLabel(L("清除筛选"))
                .accessibilityIdentifier("approval-filter-clear")
        }
    }

    private var batchFilterAction: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let candidate = makeBatchPlan()
            Button(L("拒绝筛选结果（\(candidate?.count ?? 0)）…")) {
                batchPlan = makeBatchPlan()
            }
            .buttonStyle(.borderless).font(.caption)
            .disabled(candidate == nil)
            .accessibilityIdentifier("approval-batch-reject")
        }
    }

    private func makeBatchPlan() -> ApprovalBatchPlan? {
        guard filtering, filterBeforeReveal == nil, !batch.running, workspace.available,
              workspace.isPresentedService, let revision = workspace.hostRevision else { return nil }
        let plan = batch.plan(filtered: filtered, revision: revision)
        return plan.isEmpty ? nil : plan
    }

    private func canConfirmBatch(_ plan: ApprovalBatchPlan) -> Bool {
        guard batchPlan?.id == plan.id, filtering, inspectorTabVisible, filterBeforeReveal == nil,
              workspace.available, workspace.isPresentedService, workspace.hostRevision == plan.revision else { return false }
        return !plan.includesHiddenPendingRequests(pending: workspace.approvals, visible: filtered)
    }

    private var filterSummary: some View {
        Text(L("匹配 \(filtered.count) / 全部待办 \(workspace.approvals.count)"))
            .font(.caption2).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("approval-filter-summary")
    }

    /// The confirmation freezes the ids. Nothing outside the plan is touched,
    /// and a request that arrives while this is open is not in it.
    private func batchConfirm(_ plan: ApprovalBatchPlan) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("拒绝 \(plan.count) 项审批？")).font(.caption.weight(.semibold))
            Text(L("主机：\(plan.hosts.joined(separator: L("、")))"))
                .font(.caption2).foregroundStyle(.secondary)
            Text(L("将逐个提交拒绝，每项最多一次。筛选之外和之后新到的请求不受影响。"))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Spacer()
                // Cancel is the default action: the escape key and the
                // highlighted button both do nothing.
                Button(L("取消")) { batchPlan = nil }
                    .keyboardShortcut(inspectorTabVisible ? .cancelAction : nil)
                    .accessibilityIdentifier("approval-batch-cancel")
                Button(L("拒绝 \(plan.count) 项"), role: .destructive) {
                    guard canConfirmBatch(plan) else {
                        batchPlan = nil
                        return
                    }
                    batchPlan = nil
                    Task { await runBatch(plan) }
                }
                .disabled(!canConfirmBatch(plan))
                .accessibilityIdentifier("approval-batch-confirm")
            }
        }
        .padding(10)
        .background(.orange.opacity(0.12))
    }

    @ViewBuilder private func batchResult(_ report: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(report).font(.caption).textSelection(.enabled)
                .accessibilityIdentifier("approval-batch-report")
            ForEach(batch.outcomes, id: \.id) { outcome in
                batchRow(outcome)
            }
            Button(L("清除结果")) { batch.reset() }
                .buttonStyle(.link).font(.caption2)
                .accessibilityIdentifier("approval-batch-dismiss")
        }
        .padding(10)
        .background(.quinary)
    }

    private func batchRow(_ outcome: ApprovalBatchOutcome) -> some View {
        let status: WorkbenchStatus = switch outcome.result {
        case .rejected, .alreadyDecided: .completed
        case .failed: .failed
        case .unknown: .unconfirmed
        case .expired, .noLongerPending, .notAttempted: .stopped
        }
        return VStack(alignment: .leading, spacing: 4) {
            WorkbenchPreviewText(value: outcome.host).font(.caption.weight(.semibold))
            WorkbenchStatusLabel(title: batchText(outcome.result), status: status)
        }
        .accessibilityIdentifier("approval-batch-outcome-\(outcome.id)")
    }

    private func batchText(_ result: ApprovalBatchOutcome.Result) -> String {
        switch result {
        case .rejected: L("已拒绝")
        case .alreadyDecided(let status): L("他端已处理（\(ReviewLabels.decision(status))）")
        case .expired: L("已过期")
        case .noLongerPending: L("已不在待办")
        case .failed(let message): L("失败：\(message)")
        case .unknown(let message): L("结果待确认：\(message)")
        case .notAttempted(let reason): L("未执行：\(reason)")
        }
    }

    /// Run one frozen plan. The snapshot is re-read before **each** id, so a
    /// request decided elsewhere in the meantime is skipped rather than
    /// double-decided. The plan's own revision is handed to the write, so a
    /// plan confirmed against an instance that has since been replaced stops
    /// before sending anything.
    private func runBatch(_ plan: ApprovalBatchPlan) async {
        await batch.run(plan) {
            await workspace.approvalSnapshot()
        } reject: { id in
            await workspace.rejectApproval(id, revision: plan.revision)
        }
    }

    /// Execution control lives in the approval sidebar, not the top bar: it is
    /// one decision about the shared service, kept separate from per-request
    /// approvals so a pause is never mistaken for a rejection.
    private var gateBar: some View {
        let gate = workspace.gate
        let paused = gate?.paused == true
        return HStack(spacing: 6) {
            Label(gate == nil ? L("执行状态未知") : paused ? L("执行已暂停") : L("允许执行"),
                  systemImage: gate == nil ? "questionmark.circle" : paused ? "pause.circle.fill" : "play.circle")
                .font(.caption.weight(.medium))
                .foregroundStyle(paused ? .orange : .secondary)
                .accessibilityIdentifier("gate-status")
            Spacer(minLength: 0)
            if workspace.remoteServiceName == nil || workspace.remoteManagementSupported {
                Button(paused ? L("恢复") : L("暂停")) {
                    gateMenu.toggle()
                }
                .buttonStyle(.borderless).font(.caption)
                .disabled(!workspace.available || gate == nil || workspace.gateChanging)
                .accessibilityIdentifier("gate-control")
                .popover(isPresented: $gateMenu, arrowEdge: .bottom) {
                    GateControlPopover(workspace: workspace, paused: paused, isPresented: $gateMenu)
                }
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 6)
    }

    @ViewBuilder private func card(_ request: Approval, status: String) -> some View {
        let presentation = ApprovalInboxPresentation(request: request, service: workspace.remoteServiceName)
        if status == "pending" {
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                let remaining = presentation.remainingSeconds(at: timeline.date)
                approvalCard(presentation, status: status, remaining: remaining)
                    .onChange(of: remaining == 0, initial: true) {
                        if remaining == 0 { workspace.refreshApprovals() }
                    }
            }
        } else {
            approvalCard(presentation, status: status, remaining: nil)
        }
    }

    private func approvalCard(_ presentation: ApprovalInboxPresentation, status: String, remaining: Int?) -> some View {
        let routeScope = SharedTaskServiceScope(workspace)
        let request = presentation.request
        let selected = status == "pending" && selectedApprovalID == request.id
        let busy = workspace.decisions.contains(request.id) || workspace.checkingApprovals.contains(request.id)
        let uncertain = workspace.uncertainApprovals.contains(request.id)
        let shape = RoundedRectangle(cornerRadius: 8)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                if status == "pending" {
                    Button {
                        selectedApprovalID = request.id
                        approvalListFocused = true
                    } label: {
                        WorkbenchPreviewText(value: request.host).font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("approval-select-\(request.id)")
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(NativeAppColors.accent)
                            .accessibilityLabel(L("当前选择"))
                            .accessibilityIdentifier("approval-keyboard-selected-\(request.id)")
                    }
                } else {
                    WorkbenchPreviewText(value: request.host).font(.subheadline.weight(.semibold))
                }
                Spacer(minLength: 4)
                AgentReferenceButton(reference: presentation.reference, identifier: "approval-reference-\(request.id)")
            }
            if status == "pending" {
                if uncertain {
                    WorkbenchStatusLabel(title: L("结果待确认"), status: .unconfirmed)
                } else if busy {
                    WorkbenchStatusLabel(title: L("正在等待服务确认…"), status: .active)
                } else if remaining == 0 {
                    WorkbenchStatusLabel(title: L("本地倒计时已结束，等待确认"), status: .unconfirmed)
                        .accessibilityIdentifier("approval-time-remaining")
                } else {
                    WorkbenchStatusLabel(title: L("待审批"), status: .waitingApproval)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(L("请求 ID \(presentation.shortID)"))
                    .monospaced().lineLimit(1).truncationMode(.middle)
                    .accessibilityLabel(L("请求 ID \(request.id)"))
                    .help(L("请求 ID \(request.id)"))
                let service = L("来源服务 \(presentation.service ?? L("本机"))")
                let source = presentation.source.map { L("来源 \($0)") } ?? L("来源未记录")
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Text(service).fixedSize(horizontal: true, vertical: false)
                        Text(source).fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        WorkbenchPreviewText(value: service)
                        WorkbenchPreviewText(value: source)
                    }
                }
                WorkbenchPreviewText(value: ReviewLabels.risk(request.riskLevel))
                    .foregroundStyle(request.riskLevel == "high" ? .orange : .secondary)
                if let address = request.context?.hostAddress, !address.isEmpty {
                    WorkbenchPreviewText(value: L("地址 \(address)"))
                }
                if status == "pending" && (remaining != 0 || busy || uncertain) {
                    Text(remaining.map { $0 > 0 ? L("剩余 \($0) 秒") : L("本地倒计时已结束，等待确认") } ?? L("有效期未知"))
                        .monospacedDigit()
                        .foregroundStyle(remaining == 0 ? Color.orange : .secondary)
                        .accessibilityIdentifier("approval-time-remaining")
                }
            }
            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            ApprovalCommandPreview(command: request.command, compact: embeddedInInspector)
            if let rewritten = request.rewrittenCommand {
                WorkbenchPreviewText(value: L("批准改写为 \(rewritten)"), lines: 3, truncation: .tail)
                    .textSelection(.enabled)
            }
            VStack(alignment: .leading, spacing: 3) {
                if let reason = request.context?.reason {
                    WorkbenchPreviewText(value: L("原因  \(reason)"), lines: 2, truncation: .tail)
                }
                if let change = request.context?.changeId { WorkbenchPreviewText(value: L("变更编号  \(change)")) }
                if let policy = request.context?.riskDetails?.matchedPolicy {
                    WorkbenchPreviewText(value: L("策略  \(policy)"))
                }
                if request.context?.riskDetails?.riskUnclassified == true { Text(L("当前命令语言未经过风险分类")) }
            }.font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if status == "pending" {
                Button(L("打开快捷终端")) {
                    if workspace.canOpenApprovalQuickTerminal(request) {
                        workspace.openQuickTerminal(host: request.host, command: nil)
                    }
                }
                .buttonStyle(.link)
                .font(.caption)
                .disabled(!workspace.canOpenApprovalQuickTerminal(request))
                .help(workspace.quickTerminalHelp(host: request.host))
                .accessibilityIdentifier("approval-quick-terminal-\(request.id)")
                decisionButtons(request, remaining: remaining, busy: busy, uncertain: uncertain)
                approvalDraftActions(request)
            } else {
                // Decision, delivery and execution result are three separate
                // facts. An approval only ever settles the first one.
                VStack(alignment: .leading, spacing: 4) {
                    let approved = status == "approved" || status == "approved_rewritten"
                    let decision = status == "approved" && request.rewrittenCommand != nil ? "approved_rewritten" : status
                    WorkbenchStatusLabel(title: ReviewLabels.decision(decision), status: approved ? .completed : .stopped)
                        .accessibilityIdentifier("approval-decision")
                    if approved {
                        WorkbenchStatusLabel(title: L("已提交决定 · 等待执行结果"), status: .unconfirmed)
                            .accessibilityIdentifier("approval-awaiting-result")
                    } else if status == "rejected" {
                        Text(L("已拒绝 · 未执行"))
                            .font(.caption2).foregroundStyle(.secondary)
                            .accessibilityIdentifier("approval-not-executed")
                    }
                    if let openAudit {
                        Button(L("在审计中查看来源、目标与时段")) {
                            guard workspace.review.resolved.contains(request) else {
                                workspace.noteAction(L("无法应用关联筛选。请返回原记录重新打开。"))
                                return
                            }
                            openAudit(AuditPrefill(host: request.host, source: request.context?.source,
                                                   origin: presentation.reference, originScope: routeScope))
                        }
                        .buttonStyle(.link).font(.caption)
                        .accessibilityIdentifier("approval-open-audit")
                    }
                }
            }
        }
        .padding(density == .compact ? 8 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NativeAppColors.card, in: shape)
        .overlay { shape.strokeBorder(selected ? NativeAppColors.accent : NativeAppColors.line).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approval-card-\(request.id)")
    }

    private func approvalDraftActions(_ request: Approval) -> some View {
        let plan = workspace.approvalRewritePlan(request)
        return VStack(alignment: .leading, spacing: 4) {
            if request.context?.rewritable == true {
                Button(L("改写命令…")) {
                    rewritePlan = workspace.approvalRewritePlan(request)
                }
                .disabled(plan == nil)
                .accessibilityIdentifier("approval-rewrite-open")
                .help(workspace.approvalRewriteSupported ? "" : L("当前服务无法提交审批改写。"))
            }
            ApprovalDraftActions(workspace: workspace, request: request)
        }
        .buttonStyle(.borderless)
        .font(.caption)
    }

    private func decide(_ request: Approval, _ decision: ApprovalNotificationDecision) {
        // Accessibility can open a review before the main window becomes
        // key. Only present a review here, never submit a decision.
        guard inspectorTabVisible, let window = NSApp.keyWindow ?? NSApp.mainWindow, window.isVisible else {
            workspace.noteAction(ModuleNavigationBlocker.windowUnavailable.message)
            return
        }
        Task {
            do {
                try await decisionReview.open {
                    let plan = try await workspace.prepareApprovalListDecision(request, decision: decision)
                    guard window.isVisible, workspace.isPresentedService, inspectorTabVisible else {
                        throw CancellationError()
                    }
                    return plan
                }
            } catch is CancellationError {
            } catch {
                workspace.noteError(error.localizedDescription)
            }
        }
    }

    private func decisionIssue(_ entry: ApprovalDecisionFeedback.Entry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            WorkbenchStatusLabel(title: entry.heading, status: WorkbenchStatus(decision: entry.outcome))
            WorkbenchPreviewText(value: entry.origin.title)
            WorkbenchPreviewText(value: L("请求 ID \(entry.origin.requestID)"))
                .monospaced().textSelection(.enabled)
            if let detail = entry.detail {
                WorkbenchPreviewText(value: detail, lines: 2, truncation: .tail)
                    .foregroundStyle(.secondary).textSelection(.enabled)
            }
            ViewThatFits(in: .horizontal) {
                HStack { decisionIssueActions(entry) }
                VStack(alignment: .leading) { decisionIssueActions(entry) }
            }
            .buttonStyle(.borderless)
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(NativeAppColors.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(NativeAppColors.line).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approval-decision-issue-\(entry.origin.requestID)")
    }

    @ViewBuilder private func decisionIssueActions(_ entry: ApprovalDecisionFeedback.Entry) -> some View {
        if workspace.canLocateApprovalFeedback(entry) {
            Button(L("查看审批记录")) { workspace.locateApprovalFeedback(entry) }
                .accessibilityIdentifier("approval-decision-issue-locate")
        }
        if workspace.available, workspace.remoteServiceName == entry.origin.service,
           workspace.hostRevision == entry.origin.revision, let openAudit {
            let scope = SharedTaskServiceScope(workspace)
            Button(L("查看相关审计")) {
                let origin = entry.origin
                openAudit(AuditPrefill(host: origin.host, source: origin.source,
                                       origin: origin.reference, originScope: scope))
            }
            .accessibilityIdentifier("approval-decision-issue-audit")
        }
        switch entry.outcome {
        case .unknown:
            Button(L("结果待确认 · 重新核对")) { workspace.recheckApprovalFeedback(entry) }
                .disabled(!workspace.canRecheckApprovalFeedback(entry))
                .accessibilityIdentifier("approval-decision-issue-recheck")
        case .failed:
            Button(L("关闭提示")) { workspace.approvalFeedback.dismissFailure(entry) }
                .accessibilityIdentifier("approval-decision-issue-dismiss")
        case .accepted:
            EmptyView()
        }
    }

    private func decisionButtons(_ request: Approval, remaining: Int?, busy: Bool, uncertain: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if uncertain {
                Button(L("结果待确认 · 重新核对")) { workspace.recheckApproval(request.id) }
                    .disabled(!workspace.available || busy)
                    .accessibilityIdentifier("recheck-approval")
            }
            HStack {
                Button(L("拒绝"), role: .destructive) { decide(request, .reject) }
                    .accessibilityIdentifier("reject")
                Spacer()
                Button(L("批准")) { decide(request, .approve) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("approve")
            }
            .disabled(!workspace.available || busy || uncertain || (remaining ?? 0) <= 0)
        }
    }
}

private struct ApprovalCommandPreview: View {
    let command: String
    let compact: Bool
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(L("请求原文")).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                if compact && WorkbenchCommandPreview.offersExpansion(command) {
                    Button(expanded ? L("收起") : L("展开"),
                           systemImage: expanded ? "chevron.up" : "chevron.down") {
                        expanded.toggle()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .accessibilityIdentifier("approval-command-expand")
                }
            }
            WorkbenchPreviewText(value: command, lines: compact && !expanded ? 3 : nil, truncation: .tail)
                .font(.system(compact ? .caption : .body, design: .monospaced))
                .textSelection(.enabled)
                .accessibilityIdentifier("approval-command")
        }
    }
}
