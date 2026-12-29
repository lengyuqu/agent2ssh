import AppKit
import SwiftUI
import UniformTypeIdentifiers

private extension SingleTarget {
    var kindTitle: String {
        switch self {
        case .unselected: L("尚未选择")
        case .host: L("SSH 主机")
        case .local: L("服务默认环境")
        case .namedEnvironment: L("服务命名环境")
        case .container: L("容器")
        }
    }

    func displayTitle(registered: Bool) -> String {
        guard registered else { return title }
        switch self {
        case .local: return L("登记服务（local）")
        case .namedEnvironment(let id): return L("登记服务环境（\(id)）")
        default: return title
        }
    }
}

// MARK: - Command editor

struct CommandTextEditor: NSViewRepresentable {
    @Binding var text: String
    let identifier: String
    var focusNonce: Int = 0
    var onSubmit: (() -> Void)? = nil

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CommandTextEditor
        var lastFocusNonce = 0
        init(_ parent: CommandTextEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)),
               NSEvent.modifierFlags.contains(.command) {
                parent.onSubmit?()
                return true
            }
            return false
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor.textBackgroundColor
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 6
        scroll.layer?.borderWidth = 1
        scroll.layer?.borderColor = NSColor.separatorColor.cgColor

        let textView = NSTextView()
        textView.isRichText = false
        textView.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.allowsUndo = true
        textView.isEditable = true
        textView.isSelectable = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 7, height: 7)
        textView.string = text
        textView.delegate = context.coordinator
        textView.setAccessibilityIdentifier(identifier)
        textView.setAccessibilityRole(.textArea)
        scroll.documentView = textView
        DispatchQueue.main.async {
            textView.textContainer?.containerSize = NSSize(width: max(1, scroll.contentSize.width),
                                                           height: .greatestFiniteMagnitude)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? NSTextView else { return }
        if textView.string != text {
            let selection = textView.selectedRange()
            textView.string = text
            let length = (text as NSString).length
            textView.setSelectedRange(NSRange(location: min(selection.location, length),
                                              length: min(selection.length, length - min(selection.location, length))))
        }
        if focusNonce != context.coordinator.lastFocusNonce, focusNonce > 0 {
            context.coordinator.lastFocusNonce = focusNonce
            DispatchQueue.main.async {
                guard let window = textView.window else { return }
                window.makeFirstResponder(textView)
                let end = (textView.string as NSString).length
                textView.setSelectedRange(NSRange(location: end, length: 0))
            }
        }
    }
}

// MARK: - Window controller

@MainActor
final class ExecutionWindowController: NSWindowController, NSWindowDelegate {
    let workspace: Workspace
    let model: ExecutionModel
    weak var coordinator: ExecutionCoordinator?
    private let placement: AuxiliaryWindowPlacement

    init(workspace: Workspace, model: ExecutionModel, coordinator: ExecutionCoordinator) {
        self.workspace = workspace
        self.model = model
        self.coordinator = coordinator
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = workspace.remoteServiceName.map { L("执行命令 · \($0)") } ?? L("执行命令 — Agent2SSH")
        window.minSize = NSSize(width: 980, height: 640)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ExecutionWindow(workspace: workspace, model: model,
                                                           coordinator: coordinator).nativeAppTheme())
        host.frame = NSRect(x: 0, y: 0, width: 1180, height: 760)
        window.contentView = host
        placement = AuxiliaryWindowPlacement(window: window, kind: .execution)
        super.init(window: window)
        shouldCascadeWindows = false
        window.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(appearanceChanged),
                                               name: .appearancePreferencesChanged, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func appearanceChanged() {
        window?.title = workspace.remoteServiceName.map { L("执行命令 · \($0)") } ?? L("执行命令 — Agent2SSH")
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) { placement.finishFullScreenTransition() }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { placement.finishFullScreenTransition() }

    func windowWillClose(_ notification: Notification) {
        placement.close()
        if let coordinator {
            coordinator.executionWindowClosed(self)
        } else {
            model.windowDidClose()
        }
    }
}

// MARK: - Window root

struct ExecutionWindow: View {
    let workspace: Workspace
    @Bindable var model: ExecutionModel
    let coordinator: ExecutionCoordinator

    var body: some View {
        VStack(spacing: 0) {
            header
            if workspace.available, !model.allowsPing {
                Text(L("当前远程服务不支持连通性检查。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.bottom, 8)
                    .background(NativeAppColors.chrome)
                    .accessibilityIdentifier("m12-ping-unavailable")
            }
            Divider()
            HStack(spacing: 0) {
                ExecutionHostPicker(model: model, workspace: workspace)
                    .frame(width: 236)
                Divider()
                modeContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if model.mode != .ping {
                Divider()
                footer
            }
        }
        .relatedNavigation(.execute, workspace: workspace, host: navigationHost)
        .background(NativeAppColors.canvas)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("execution-window")
        .alert(L("用这条命令替换未提交的草稿？"),
               isPresented: Binding(get: { model.pendingPrefill?.needsConfirmation == true },
                                    set: { if !$0 { model.cancelPrefill() } }),
               presenting: model.pendingPrefill) { prefill in
            Button(L("替换草稿")) { model.applyPrefill(prefill) }
                .accessibilityIdentifier("exec-prefill-replace")
            Button(L("保留原草稿"), role: .cancel) { model.cancelPrefill() }
                .accessibilityIdentifier("exec-prefill-keep")
        } message: { prefill in
            Text(MainWindow.prefillMessage(prefill, current: model.singleTarget))
        }
        .onAppear {
            model.sync(hosts: workspace.hosts, groups: workspace.hostGroups)
            model.observeApprovals(workspace.approvals)
        }
        .task(id: workspace.hostRevision) {
            if model.sshOnly && model.allowsLocalTarget && !model.localEnvironmentsLoaded {
                await model.loadLocalEnvironments()
            }
        }
        .onChange(of: workspace.hosts) { _, hosts in
            model.sync(hosts: hosts, groups: workspace.hostGroups)
        }
        .onChange(of: workspace.proxies) { _, _ in model.reconcilePingRoutes() }
        .onChange(of: workspace.syncedAt) { _, _ in model.reconcilePingRoutes() }
        .onChange(of: workspace.hostGroups.map { "\($0.id)|\($0.name)|\($0.color)|\($0.sortOrder)" }) { _, _ in
            model.sync(hosts: workspace.hosts, groups: workspace.hostGroups)
        }
        .onChange(of: workspace.approvals.map(\.id)) { _, _ in
            model.observeApprovals(workspace.approvals)
        }
    }

    private var navigationHost: String? {
        guard model.mode == .single, !model.singleTargetNeedsConfirmation,
              case let .host(alias) = model.singleTarget else { return nil }
        return alias
    }

    private var header: some View {
        HStack(spacing: 12) {
            Label(L("执行命令"), systemImage: "play.rectangle")
                .font(.headline)
            if let service = workspace.remoteServiceName {
                Text(L("远程服务 · \(service)")).foregroundStyle(.secondary)
                    .accessibilityIdentifier("remote-workflow-execution-source")
            } else {
                Text(L("本地服务")).foregroundStyle(.secondary)
                    .accessibilityIdentifier("exec-local-service-source")
            }
            Picker(L("执行模式"), selection: Binding(get: { model.mode }, set: { model.setMode($0) })) {
                ForEach(model.allowsPing ? ExecutionMode.allCases : [.single, .batch]) { mode in
                    Label(mode.title, systemImage: mode.symbol).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 360)
            .accessibilityIdentifier("exec-mode")
            Spacer()
            ExecutionPhaseBadge(phase: displayPhase)
                .accessibilityIdentifier("exec-status")
            if !workspace.available {
                Label(model.sshOnly ? L("远程服务不可用") : L("本地服务不可用"), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("exec-service-unavailable")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
        .background(NativeAppColors.chrome)
    }

    private var displayPhase: ExecutionPhase {
        switch model.mode {
        case .single: model.singleDisplayPhase
        case .batch: model.batchDisplayPhase
        case .ping: model.pingPhase
        }
    }

    @ViewBuilder private var modeContent: some View {
        switch model.mode {
        case .single: ExecutionSinglePane(model: model, workspace: workspace)
        case .batch: ExecutionBatchPane(model: model, workspace: workspace)
        case .ping: ExecutionPingPane(model: model)
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
            Text(model.sshOnly
                 ? L("审批由所选远程服务处理。断线或关闭窗口后，请到该服务核对结果。")
                 : L("每次点击只发送一次请求；超时、断线或关闭窗口都不会自动重试，关闭窗口只取消本地等待，不终止远端进程。执行留痕见主窗口审计。"))
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 8)
            if model.pendingApprovalCount > 0 {
                Label(L("本机待审批 \(model.pendingApprovalCount)"), systemImage: "checkmark.shield")
                    .font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("exec-pending-approvals")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 28)
        .background(NativeAppColors.chrome)
        .accessibilityIdentifier("exec-footer")
    }
}

// MARK: - Host picker

private struct ExecutionHostPicker: View {
    @Bindable var model: ExecutionModel
    let workspace: Workspace

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(L("执行目标")).font(.headline)
                Spacer()
                if model.mode != .single {
                    Text(L("已选 \(selectionCount)")).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("exec-selected-count")
                }
            }
            .padding(.horizontal, 12).padding(.top, 10)

            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
                TextField(L("搜索主机、分组、标签"), text: Binding(get: { model.hostQuery },
                                                             set: { model.setHostQuery($0) }))
                    .textFieldStyle(.plain)
                    .accessibilityIdentifier("exec-host-search")
                if !model.hostQuery.isEmpty {
                    Button(L("清除"), systemImage: "xmark.circle.fill") { model.setHostQuery("") }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8).frame(height: 28)
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
            .padding(.horizontal, 10)

            HStack(spacing: 6) {
                Picker(L("分组"), selection: Binding(get: { model.groupFilter ?? "" },
                                                 set: { model.setGroupFilter($0.isEmpty ? nil : $0) })) {
                    Text(L("全部分组")).tag("")
                    ForEach(model.groupChoices, id: \.id) { choice in
                        Text(choice.title).tag(choice.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("exec-group-filter")
                Picker(L("标签"), selection: Binding(get: { model.tagFilter ?? "" },
                                                 set: { model.setTagFilter($0.isEmpty ? nil : $0) })) {
                    Text(L("全部标签")).tag("")
                    ForEach(model.tagChoices, id: \.self) { tag in
                        Text(tag).tag(tag)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("exec-tag-filter")
            }
            .padding(.horizontal, 10)

            if model.mode != .single {
                HStack(spacing: 8) {
                    Button(L("全选筛选")) { selectFiltered() }
                        .buttonStyle(.borderless).font(.caption)
                        .accessibilityIdentifier("exec-select-filtered")
                    Button(L("清除")) { clearSelection() }
                        .buttonStyle(.borderless).font(.caption)
                        .accessibilityIdentifier("exec-clear-selection")
                    Spacer()
                }
                .padding(.horizontal, 12)
            }

            Divider()
            if model.mode == .single && model.allowsLocalTarget {
                LocalTargetSection(model: model, workspace: workspace)
                Divider().padding(.vertical, 2)
            }

            if model.filteredSections.isEmpty {
                Text(model.hosts.isEmpty ? L("尚未读到 SSH 主机") : L("没有匹配的主机"))
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.top, 8)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(model.filteredSections) { section in
                            Text(section.title)
                                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                .padding(.horizontal, 12).padding(.top, 6).padding(.bottom, 2)
                            ForEach(section.hosts) { host in
                                hostRow(host)
                                    .padding(.horizontal, 6)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .accessibilityIdentifier("exec-host-list")
            }
        }
        .background(NativeAppColors.chrome)
    }

/// The "本机环境" group of the single-target picker (PM16).
///
/// It is a group inside the existing selector, not a second list: local
/// environments never appear in the SSH host sidebar, never take part in batch
/// runs, ping, playbooks or broadcast, and picking one does not change the
/// sidebar's selection.
///
/// Every row shows what the daemon said. A row that is invalid, or a diagnostic
/// row for `environments.toml` itself, is drawn disabled with its reason and
/// cannot be selected — "the definition failed to parse" must not look like "the
/// shell is missing" and must never become a runnable target.
private struct LocalTargetSection: View {
    @Bindable var model: ExecutionModel
    let workspace: Workspace

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text(model.sshOnly ? L("服务环境") : L("本机环境")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                if model.localEnvironmentsLoading {
                    ProgressView().controlSize(.mini)
                }
                Spacer(minLength: 0)
                Button {
                    Task { await model.loadLocalEnvironments() }
                } label: {
                    Image(systemName: "arrow.clockwise").font(.caption2)
                }
                .buttonStyle(.plain)
                .help(L("刷新可用的执行环境"))
                .accessibilityLabel(L("刷新本机环境"))
                .accessibilityIdentifier("exec-local-env-refresh")
            }
            .padding(.horizontal, 12).padding(.top, 4)

            if !model.sshOnly {
                VStack(alignment: .leading, spacing: 4) {
                    LocalEnvironmentEditorButton(workspace: workspace)
                    ContainerCapturePicker(store: workspace.containers, model: model)
                }
                .padding(.horizontal, 12)
            }

            if let error = model.localEnvironmentsError {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("无法读取可用的执行环境。"))
                        .font(.caption2).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("exec-local-env-error")
                    WorkbenchTechnicalDetails(text: error, identifier: "exec-local-env-technical")
                }
                .padding(.horizontal, 12).padding(.bottom, 2)
            }

            // The default target is always present: it needs no definition, so a
            // daemon without the list route still offers it.
            let defaultEnvironment = model.localEnvironments.environment(id: "local")
            row(id: "local", title: SingleTarget.local.displayTitle(registered: model.sshOnly),
                detail: defaultEnvironment?.disabledReason ?? (model.sshOnly
                    ? L("在所选远程服务的机器上执行") : L("在这台 Mac 上执行")),
                symbol: "desktopcomputer", enabled: defaultEnvironment?.isSelectable ?? true)
            if let inventory = model.localEnvironments.inventory, let shells = inventory.shells {
                LocalShellInventoryView(inventory: inventory, shells: shells)
            }

            ForEach(model.localEnvironments.selectable.filter { !$0.isDefault }) { environment in
                row(id: environment.id, title: environment.shortID,
                    detail: environment.detailLine,
                    symbol: environment.isBuiltin ? "terminal" : "wrench.and.screwdriver",
                    enabled: true)
            }

            ForEach(model.localEnvironments.disabled.filter { !$0.isDefault }) { environment in
                row(id: environment.id, title: environment.shortID,
                    detail: environment.disabledReason ?? L("不可用"),
                    symbol: "exclamationmark.triangle",
                    enabled: false)
            }

            if model.localEnvironments.selectable.count <= 1, model.localEnvironmentsLoaded,
               model.localEnvironmentsError == nil {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("当前只有默认执行环境可用。"))
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityIdentifier("exec-local-env-none")
                    WorkbenchTechnicalDetails(
                        text: "local-environments.list · environments.toml", identifier: "exec-local-env-configuration")
                }
                .padding(.horizontal, 12).padding(.bottom, 2)
            }
        }
    }

    private func row(id: String, title: String, detail: String, symbol: String, enabled: Bool) -> some View {
        let target: SingleTarget = id == "local" ? .local : .namedEnvironment(id)
        let selected = !model.singleTargetNeedsConfirmation && model.singleTarget == target
        return Button {
            model.setSingleTarget(target)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : (enabled ? Color.secondary : Color.secondary.opacity(0.4)))
                Image(systemName: symbol)
                    .foregroundStyle(enabled ? Color.secondary : Color.secondary.opacity(0.4))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).fontWeight(.medium)
                        .foregroundStyle(enabled ? .primary : .secondary)
                    Text(detail)
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.accentColor.opacity(0.14) : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .padding(.horizontal, 6)
        .accessibilityIdentifier(id == "local" ? "exec-target-local" : "exec-target-env-\(id)")
        .accessibilityLabel(enabled
                            ? L("\(title)，\(detail)")
                            : L("\(title)，不可用：\(detail)"))
        .help(enabled ? detail : L("不可选：\(detail)"))
    }
}

    private var selectionCount: Int {
        switch model.mode {
        case .single: 1
        case .batch: model.selectedBatchTargets.count
        case .ping: model.selectedPingTargets.count
        }
    }

    private func selectFiltered() {
        switch model.mode {
        case .batch: model.selectFilteredBatchHosts()
        case .ping: model.selectFilteredPingHosts()
        case .single: break
        }
    }

    private func clearSelection() {
        switch model.mode {
        case .batch: model.clearBatchSelection()
        case .ping: model.clearPingSelection()
        case .single: break
        }
    }

    private func hostRow(_ host: Host) -> some View {
        let selected: Bool = switch model.mode {
        case .single: !model.singleTargetNeedsConfirmation && model.singleTarget == .host(host.name)
        case .batch: model.batchSelection.contains(host.name)
        case .ping: model.pingSelection.contains(host.name)
        }
        return Button {
            switch model.mode {
            case .single: model.setSingleTarget(.host(host.name))
            case .batch: model.toggleBatchHost(host.name)
            case .ping: model.togglePingHost(host.name)
            }
        } label: {
            HStack(spacing: 6) {
                if model.mode != .single {
                    Image(systemName: selected ? "checkmark.square.fill" : "square")
                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                } else {
                    Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                }
                Image(systemName: "server.rack").font(.caption).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(host.name).fontWeight(.medium).lineLimit(1)
                    Text(host.address).font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    let tags = (host.tags ?? []).joined(separator: " · ")
                    if !tags.isEmpty {
                        Text(tags).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(selected ? Color.accentColor.opacity(0.16) : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("exec-host-\(host.name)")
        .accessibilityLabel(L("\(host.name)，\(host.address)\(selected ? L("，已选") : "")"))
    }
}

// MARK: - Shared pieces

private struct ExecutionPhaseBadge: View {
    let phase: ExecutionPhase

    var body: some View {
        let color: Color = switch phase {
        case .idle, .checkingRisk: .secondary
        case .awaitingApproval: .orange
        case .running: .accentColor
        case .success, .pingFinished: .green
        case .batchFinished(let successful, let failed, let skipped):
            successful > 0 && failed == 0 && skipped == 0 ? .green : .orange
        case .serviceUnavailable, .unknown, .notExecuted, .noExitCode: .orange
        case .nonZeroExit, .timedOut, .rejected, .failed: .red
        }
        HStack(spacing: 5) {
            if phase == .running || phase == .checkingRisk || phase == .awaitingApproval {
                ProgressView().controlSize(.mini)
            } else {
                Circle().fill(color).frame(width: 7, height: 7)
            }
            Text(phase.title).font(.callout.weight(.medium)).foregroundStyle(color)
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(color.opacity(0.12), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L("状态：\(phase.title)"))
    }
}

private struct ExecutionRiskPanel: View {
    let risk: RiskAssessment
    let force: Bool
    let isLocal: Bool
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                if risk.checking {
                    ProgressView().controlSize(.mini)
                    Text(L("正在检查风险…")).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("exec-risk-checking")
                } else if let level = risk.riskLevel {
                    Text(ReviewLabels.risk(level))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(riskColor(level))
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(riskColor(level).opacity(0.15), in: Capsule())
                        .accessibilityIdentifier("exec-risk")
                    if risk.blocked {
                        Text(L("预览判定为阻止；提交仍会被服务端拒绝并记入审计。"))
                            .font(.caption).foregroundStyle(.red)
                    } else if risk.requiresApproval && !force {
                        Text(L("可能需要审批：请核对目标、命令及审批请求。"))
                            .font(.caption).foregroundStyle(.orange)
                    } else if force && risk.requiresApproval {
                        Text(L("已启用跳过人工审批。其他执行规则仍然适用。"))
                            .font(.caption).foregroundStyle(.orange)
                    }
                } else if !risk.checking {
                    Text(L("输入命令后自动预览")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            if risk.localTarget || isLocal {
                Text(L("提交后会检查所选环境的执行权限。"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("exec-local-risk-scope")
            }
            if let policy = risk.policy {
                Text(L("主机策略：\(policy.host) · 低风险 \(HostPolicySummary.approvalModeLabel(policy.low)) · 中风险 \(HostPolicySummary.approvalModeLabel(policy.medium)) · 高风险 \(HostPolicySummary.approvalModeLabel(policy.high))"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("exec-policy")
                if policy.aiAllowed == false {
                    Text(L("此主机仅允许人工操作；本客户端的自动化请求可能被策略拒绝。"))
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            if !risk.warnings.isEmpty {
                ForEach(risk.warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            if risk.error != nil {
                Label(L("无法获取风险预览。提交时仍会检查执行权限。"), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("exec-risk-error")
            }
            WorkbenchTechnicalDetails(text: risk.technicalDetails(isLocal: isLocal), identifier: "exec-risk-technical")
            Text(L("风险预览不等于已取得执行授权；实际权限由提交时的服务端校验、策略与审批决定。"))
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 8))
    }

    private func riskColor(_ level: String) -> Color {
        switch level.lowercased() {
        case "low": .green
        case "medium": .orange
        case "high": .red
        case "blocked": .red
        default: .secondary
        }
    }
}

private struct ApprovalBanner: View {
    let model: ExecutionModel
    let trace: ExecutionRunTrace
    let phase: ExecutionPhase
    let targets: [String]

    var body: some View {
        if phase.isActive && (hostPending > 0 || isPredicted) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "checkmark.shield").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    // Two separate facts, never merged into one claim:
                    // the preview's prediction about *this* command, and how
                    // many requests this app has pending on the *host*. The
                    // protocol cannot prove a given card belongs to this run, so
                    // neither line says "this command is waiting on that card".
                    Text(headline)
                        .font(.callout.weight(.semibold)).foregroundStyle(.orange)
                    Text(detail)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.35)))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("exec-approval-banner")
        }
    }

    /// Requests this app has pending on the run's own host(s).
    private var hostPending: Int {
        guard trace.service == model.executionBinding else { return 0 }
        return targets.reduce(0) { $0 + model.pendingApprovals(for: $1) }
    }

    private var isPredicted: Bool { phase == .awaitingApproval }

    private var headline: String {
        if isPredicted { return L("风险预览显示本次操作可能需要审批") }
        return L("审批侧栏有 \(hostPending) 条本机待决定请求")
    }

    private var detail: String {
        if let service = trace.serviceAlias {
            return L("请在原服务「\(service)」按审批请求标识核对。批准后仍需等待执行结果。")
        }
        var lines = [String]()
        if isPredicted {
            lines.append(L("请核对审批请求上的目标和命令。"))
        }
        if hostPending > 0 {
            lines.append(L("这些目标共有 \(hostPending) 条待决定的请求。"))
        }
        lines.append(L("请在主窗口的审批侧栏按请求标识核对。批准后仍需等待执行结果。"))
        return lines.joined(separator: "")
    }
}

private struct OutputBlock: View {
    let title: String
    let text: String
    let identifier: String
    var maxHeight: CGFloat = 180

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ScrollView {
                Text(text.isEmpty ? L("（空）") : text)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(text.isEmpty ? .secondary : .primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(minHeight: 42, maxHeight: maxHeight)
            .background(.quinary, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
            .accessibilityIdentifier(identifier)
        }
    }
}

private func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

/// Technical text already supplied by the operation. Copy the same text the
/// user can inspect, without adding request bodies or configuration values.
struct WorkbenchTechnicalDetails: View {
    let text: String?
    let identifier: String
    @State private var disclosed = false
    @State private var copiedText: String?

    var body: some View {
        if let text, !text.isEmpty {
            DisclosureGroup(isExpanded: $disclosed) {
                VStack(alignment: .leading, spacing: 5) {
                    ScrollView {
                        Text(text)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("\(identifier)-raw")
                    }
                    .frame(maxHeight: 140)
                    Button(copiedText == text ? L("已复制") : L("复制详情")) {
                        copyToPasteboard(text)
                        copiedText = text
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("\(identifier)-copy")
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .contain)
            } label: {
                // An identifier on the entire group overrides the copy button on macOS.
                Text(L("技术详情")).accessibilityIdentifier(identifier)
            }
            .font(.caption)
        }
    }
}

// MARK: - Single mode

private struct ExecutionSinglePane: View {
    @Bindable var model: ExecutionModel
    let workspace: Workspace
    @State private var backgroundSubmission: TaskSubmission?
    @State private var choosingStdinFile = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(L("单机执行")).font(.title3.weight(.semibold))
                    Text(selectedTargetTitle).font(.callout).foregroundStyle(.secondary)
                        .accessibilityIdentifier("exec-single-target")
                    Spacer()
                }
                targetChoices
                commandEditor
                ExecutionRiskPanel(risk: model.singleRisk, force: model.force,
                                   isLocal: !model.singleTargetNeedsConfirmation && model.singleTarget.isLocal,
                                   title: L("风险与策略"))
                if let error = model.singleFormError ?? model.executionServiceChange {
                    Text(error).font(.callout).foregroundStyle(.red)
                        .accessibilityIdentifier("exec-form-error")
                }
                singleTargetReview
                HStack(spacing: 10) {
                    Button {
                        model.runSingle()
                    } label: {
                        Label(runTitle, systemImage: "play.fill")
                            .frame(minWidth: 110)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: [.command])
                    .disabled(!model.canRunSingle)
                    .help(L("发送一次执行请求（⌘↩）"))
                    .accessibilityIdentifier("exec-run")
                    if workspace.supportsShared("exec.tasks") {
                        Button(L("后台执行…")) {
                            if model.canRunSingle, let request = model.prepareSingleRequest(),
                               let revision = workspace.hostRevision,
                               let route = workspace.sharedHostRoute(request.host) {
                                backgroundSubmission = .single(request, UUID(), revision, route)
                            }
                        }
                        .disabled(model.singleTarget.isLocal || !model.canRunSingle ||
                            model.singleTarget.hostName.flatMap { workspace.sharedHostRoute($0) } == nil)
                        .accessibilityIdentifier("exec-single-background")
                    }
                    if model.singleBusy { ProgressView().controlSize(.small) }
                    Spacer()
                    Button(L("高级选项 \(model.showAdvanced ? "▲" : "▼")")) {
                        model.showAdvanced.toggle()
                    }
                    .buttonStyle(.borderless).font(.caption)
                    .accessibilityIdentifier("exec-advanced-toggle")
                }
                if model.showAdvanced { advancedFields }
                let draftTarget: SingleTarget = model.singleTargetNeedsConfirmation ? .unselected : model.singleTarget
                if let run = model.singleRun {
                    ApprovalBanner(model: model, trace: run.trace, phase: run.phase, targets: [run.request.host])
                }
                SingleResultView(run: model.singleRun, currentTarget: draftTarget,
                                 currentCommand: model.singleCommand, currentBinding: model.executionBinding)
            }
            .padding(14)
        }
        .fileImporter(isPresented: $choosingStdinFile, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): Task { await model.loadStdinFile(url) }
            case .failure: model.reportStdinPickerError()
            }
        }
        .sheet(item: $backgroundSubmission) { submission in
            SharedTasksView(workspace: workspace, submission: submission)
                .frame(width: 620, height: 510)
                .overlay(alignment: .topTrailing) {
                    Button(L("关闭")) { backgroundSubmission = nil }
                        .padding(.trailing, 90).padding(.top, 9)
                }
        }
    }

    private var singleTargetReview: some View {
        let target: SingleTarget = model.singleTargetNeedsConfirmation ? .unselected : model.singleTarget
        return HStack(spacing: 10) {
            Text(L("目标类型：\(target.kindTitle)"))
            if case .host(let host) = target, let profile = model.executionRoute(host)?.profiles.first {
                Text(L("SSH 端点：\(profile.executionEndpoint)")).textSelection(.enabled)
            } else if let host = target.hostField {
                Text(L("目标 ID：\(host)")).textSelection(.enabled)
            }
        }
        .font(.caption).foregroundStyle(.secondary)
        .accessibilityIdentifier("exec-single-target-scope")
    }

    private var selectedTargetTitle: String {
        model.singleTargetNeedsConfirmation ? L("请重新选择目标")
            : model.singleTarget.displayTitle(registered: model.sshOnly)
    }

    @ViewBuilder private var targetChoices: some View {
        if model.consoleSSHHost != nil || model.singleTargetNeedsConfirmation || model.singleTarget == .unselected {
            VStack(alignment: .leading, spacing: 6) {
                if model.singleTargetNeedsConfirmation || model.singleTarget == .unselected {
                    Text(L("请选择此次执行的目标。"))
                        .font(.callout).foregroundStyle(.orange)
                        .accessibilityIdentifier("exec-single-target-review")
                }
                HStack(spacing: 8) {
                    if let host = model.consoleSSHHost {
                        Button(L("当前 SSH 主机：\(host)")) { model.setSingleTarget(.host(host)) }
                            .accessibilityIdentifier("exec-target-current-ssh")
                    }
                    if model.allowsLocalTarget {
                        Button(SingleTarget.local.displayTitle(registered: model.sshOnly)) {
                            model.setSingleTarget(.local)
                        }
                        .disabled(model.localEnvironments.environment(id: "local")?.available == false)
                        .accessibilityIdentifier("exec-target-choose-local")
                    }
                    if model.singleTargetNeedsConfirmation, model.singleTarget != .unselected,
                       model.singleTarget != .local, model.singleTarget.hostName != model.consoleSSHHost {
                        Button(L("沿用上次目标：\(model.singleTarget.displayTitle(registered: model.sshOnly))")) {
                            model.setSingleTarget(model.singleTarget)
                        }
                        .accessibilityIdentifier("exec-target-keep-single")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private var runTitle: String {
        if let run = model.singleRun, run.phase.isActive {
            let target = run.target.displayTitle(registered: model.sshOnly)
            return run.phase == .awaitingApproval ? L("已提交至 \(target)，预计需要审批…")
                : L("正在 \(target) 执行…")
        }
        if model.singleTargetNeedsConfirmation || model.singleTarget == .unselected {
            return L("请重新选择目标")
        }
        return L("在 \(selectedTargetTitle) 执行")
    }

    private var commandEditor: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(L("命令")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(L("多行、中文均可；⌘↩ 执行")).font(.caption2).foregroundStyle(.tertiary)
                Spacer()
            }
            ZStack(alignment: .topLeading) {
                CommandTextEditor(
                    text: Binding(get: { model.singleCommand }, set: { model.setSingleCommand($0) }),
                    identifier: "exec-command",
                    focusNonce: model.focusCommandNonce,
                    onSubmit: { model.runSingle() }
                )
                .frame(height: 112)
                if model.singleCommand.isEmpty {
                    Text(L("输入要在 SSH 主机或本机执行的命令…"))
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 11).padding(.vertical, 9)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private var advancedFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !model.sshOnly || !model.singleTarget.isLocal { ForceField(model: model) }
            HStack(spacing: 12) {
                LabeledField(L("超时（秒）")) {
                    TextField(L("默认 60"), text: Binding(get: { model.singleTimeoutText },
                                                        set: { model.setSingleTimeoutText($0) }))
                        .accessibilityIdentifier("exec-timeout")
                }
                LabeledField(L("输出上限")) {
                    HStack {
                        if model.outputLimitUnit == .bytes {
                            TextField("4194304", text: Binding(get: { model.maxOutputBytesText ?? "" },
                                                               set: { model.maxOutputBytesText = $0 }))
                                .accessibilityLabel(L("输出上限（字节）"))
                                .accessibilityIdentifier("exec-max-output-bytes")
                        } else {
                            TextField(L("默认 4"), text: $model.maxOutputMiBText)
                                .accessibilityLabel(L("输出上限（MiB）"))
                                .accessibilityIdentifier("exec-max-output")
                        }
                        Picker(L("输出上限单位"), selection: Binding(
                            get: { model.outputLimitUnit }, set: { model.setOutputLimitUnit($0) }
                        )) {
                            ForEach(ExecutionOutputUnit.allCases, id: \.self) { unit in
                                Text(unit.label).tag(unit)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("exec-max-output-unit")
                        .fixedSize()
                    }
                }
            }
            if let bytes = model.effectiveOutputBytes {
                Text(L("输出上限：\(bytes) 字节")).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("exec-max-output-effective")
            } else if let error = model.outputLimitError {
                Text(error).font(.caption).foregroundStyle(.red)
                    .accessibilityIdentifier("exec-max-output-error")
            }
            LabeledField(L("原因（reason）")) {
                TextField(L("可选：记录到审计与审批卡"), text: Binding(get: { model.reasonText },
                                                                       set: { model.reasonText = $0 }))
                    .accessibilityIdentifier("exec-reason")
            }
            HStack(spacing: 12) {
                LabeledField(L("变更编号（change_id）")) {
                    TextField(L("可选"), text: Binding(get: { model.changeIdText },
                                                     set: { model.changeIdText = $0 }))
                        .accessibilityIdentifier("exec-change-id")
                }
                LabeledField(L("影响说明（side_effect）")) {
                    TextField(L("可选"), text: Binding(get: { model.sideEffectText },
                                                     set: { model.sideEffectText = $0 }))
                        .accessibilityIdentifier("exec-side-effect")
                }
            }
            stdinFields
        }
        .padding(10)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 8))
    }

    private var stdinFields: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(L("标准输入（stdin）")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button(L("选择 UTF-8 文件…")) { choosingStdinFile = true }
                    .disabled(model.singleTarget.containerTarget != nil)
                    .accessibilityIdentifier("exec-stdin-choose")
                Button(L("清除标准输入")) { model.clearStdin() }
                    .disabled(model.stdinFileURL == nil && model.stdinFileError == nil && model.stdinText.isEmpty)
                    .accessibilityIdentifier("exec-stdin-clear")
            }
            if let url = model.stdinFileURL {
                Text(url.lastPathComponent)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("exec-stdin-file")
                if model.stdinFileLoading {
                    ProgressView(L("正在读取标准输入文件…")).controlSize(.small)
                } else if let file = model.stdinFile, model.stdinFileError == nil {
                    let title = file.byteCount == 0
                        ? L("空文件 · 发送空 stdin")
                        : (file.previewIsPartial
                           ? L("预览前 4096 字节 · 共 \(file.byteCount) 字节")
                           : L("文件预览 · \(file.byteCount) 字节"))
                    OutputBlock(title: title, text: file.preview, identifier: "exec-stdin-preview", maxHeight: 100)
                }
            } else {
                ZStack(alignment: .topLeading) {
                    CommandTextEditor(text: $model.stdinText, identifier: "exec-stdin")
                        .frame(height: 54)
                        .disabled(model.singleTarget.containerTarget != nil)
                    if model.stdinText.isEmpty {
                        Text(L("可选：写入远端命令的 stdin，发送后关闭管道"))
                            .font(.caption).foregroundStyle(.tertiary)
                            .padding(.horizontal, 9).padding(.vertical, 7)
                            .allowsHitTesting(false)
                    }
                }
            }
            if let error = model.stdinFileError {
                Text(error).font(.caption).foregroundStyle(.red)
                    .accessibilityIdentifier("exec-stdin-error")
            }
        }
        .accessibilityElement(children: .contain)
    }
}

private struct ForceField: View {
    @Bindable var model: ExecutionModel

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Toggle(L("跳过人工审批"), isOn: Binding(get: { model.force }, set: { model.setForce($0) }))
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("exec-force")
            Text(L("启用后将跳过人工审批。其他执行规则仍然适用，操作会记入审计。"))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct LabeledField<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content.textFieldStyle(.roundedBorder)
        }
    }
}

struct ExecutionFailureEvidenceView: View {
    let evidence: ExecFailureEvidence

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if evidence.dispatched == false {
                Text(L("命令尚未派发。")).font(.caption).foregroundStyle(.orange)
            } else if evidence.outcomeUnknown == true {
                Text(L("远端结果待确认，不会自动重发。")).font(.caption).foregroundStyle(.orange)
            } else if evidence.processStopped == true {
                Text(L("远端进程已停止。")).font(.caption).foregroundStyle(.secondary)
            }
            if evidence.outputComplete == false || evidence.truncated == true {
                Text(L("以下为已捕获的部分输出。")).font(.caption).foregroundStyle(.orange)
            }
            if let stdout = evidence.stdout, !stdout.isEmpty {
                OutputBlock(title: L("标准输出（stdout）"), text: stdout, identifier: "exec-partial-stdout")
            }
            if let stderr = evidence.stderr, !stderr.isEmpty {
                OutputBlock(title: L("标准错误（stderr）"), text: stderr, identifier: "exec-partial-stderr")
            }
        }
        .accessibilityIdentifier("exec-failure-evidence")
    }
}

private extension RemoteEditorRoutePayload.Profile {
    var executionEndpoint: String {
        let address = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(address):\(port ?? 22)"
    }
}

private struct ExecutionRunMetadata: View {
    let trace: ExecutionRunTrace
    let startedAt: Date
    let reference: AgentOperationReference
    let identifier: String

    var body: some View {
        let service = trace.serviceAlias.map { L("远程服务 · \($0)") } ?? L("本地服务")
        let source = trace.source ?? L("未知")
        let start = startedAt.formatted(date: .abbreviated, time: .standard)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 14) {
                Text(L("执行服务：\(service)"))
                    .accessibilityIdentifier("\(identifier)-service")
                Text(L("请求来源：\(source)"))
                    .accessibilityIdentifier("\(identifier)-source")
                Text(L("本地开始时间：\(start)"))
                    .accessibilityIdentifier("\(identifier)-started")
            }
            .textSelection(.enabled)
            HStack(spacing: 4) {
                Text(L("本地运行 ID：\(reference.id)"))
                    .monospaced().textSelection(.enabled)
                    .accessibilityIdentifier("\(identifier)-local-run-id")
                AgentReferenceButton(reference: reference, identifier: "\(identifier)-copy-local-run")
            }
            Text(L("本地运行 ID 仅用于在此窗口对照。服务请求使用各自的标识。"))
        }
        .font(.caption).foregroundStyle(.secondary)
    }
}

private struct SingleResultView: View {
    let run: SingleRun?
    let currentTarget: SingleTarget
    let currentCommand: String
    let currentBinding: ExecutionServiceBinding?
    @State private var copied = false

    var body: some View {
        if let run {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(L("执行结果")).font(.headline)
                    ExecutionPhaseBadge(phase: run.phase)
                    if run.target != currentTarget || run.request.command != currentCommand
                        || run.trace.service != currentBinding {
                        Text(L("当前草稿与这次提交不同。"))
                            .font(.caption).foregroundStyle(.orange)
                            .accessibilityIdentifier("exec-result-stale")
                    }
                    Spacer()
                    if let result = run.result {
                        Button(copied ? L("已复制") : L("复制结果")) {
                            copyToPasteboard(ExecutionModel.copyText(for: result))
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                        }
                        .accessibilityIdentifier("exec-copy")
                    }
                }
                ExecutionRunMetadata(trace: run.trace, startedAt: run.startedAt,
                                     reference: run.trace.reference(id: run.id, host: run.request.host),
                                     identifier: "exec-single-run")
                VStack(alignment: .leading, spacing: 3) {
                    let title = run.target.displayTitle(registered: run.trace.serviceAlias != nil)
                    Text(L("目标：\(title)")).font(.caption).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text(L("目标类型：\(run.target.kindTitle)"))
                        .font(.caption).foregroundStyle(.secondary)
                    if let profile = run.trace.routes[run.request.host]?.profiles.first {
                        Text(L("SSH 端点：\(profile.executionEndpoint)"))
                            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Text(L("命令：\(run.request.command)"))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
                }
                if run.phase.isActive {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(run.phase == .awaitingApproval ? L("请求已提交，预计需要审批。") : L("正在等待执行结果…"))
                            .font(.callout)
                    }
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quinary, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityIdentifier("exec-result-progress")
                }
                if let detail = run.userFailureMessage ?? run.phase.workbenchDetail {
                    Text(detail).font(.caption).foregroundStyle(run.phase.isFailure ? .red : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("exec-result-detail")
                }
                if let evidence = run.failureEvidence { ExecutionFailureEvidenceView(evidence: evidence) }
                if let result = run.result {
                    resultMetadata(result)
                    if result.isTruncated {
                        Label(L("输出已截断：丢弃中间 \(result.droppedBytes) 字节，仅保留首尾。"), systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.orange)
                            .accessibilityIdentifier("exec-truncated")
                    }
                    if let side = result.sideEffect, !side.isEmpty {
                        Text(L("声明影响：\(side)")).font(.caption).foregroundStyle(.secondary)
                    }
                    OutputBlock(title: L("标准输出（stdout）"), text: result.stdout, identifier: "exec-stdout")
                    OutputBlock(title: L("标准错误（stderr）"), text: result.stderr, identifier: "exec-stderr")
                } else if let details = run.failureTechnicalDetails {
                    WorkbenchTechnicalDetails(text: details, identifier: "exec-error")
                }
            }
            .padding(12)
            .background(.quinary.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("exec-result")
        } else {
            ContentUnavailableView(L("尚未执行命令"), systemImage: "play.rectangle",
                                   description: Text(L("选择左侧目标，输入命令后点击「执行命令」。风险预览不会执行任何操作。")))
                .frame(maxWidth: .infinity, minHeight: 150)
                .accessibilityIdentifier("exec-result-empty")
        }
    }

    @ViewBuilder private func resultMetadata(_ result: ExecResult) -> some View {
        HStack(spacing: 12) {
            metadata(L("退出码"), result.exitCode.map(String.init) ?? L("空（未取得）"),
                     identifier: "exec-exit-code",
                     help: result.exitCode == nil ? L("exit_code 为 null，不能当作 0") : nil)
            metadata(L("耗时"), "\(result.durationMs) ms", identifier: "exec-duration")
            metadata(L("风险"), ReviewLabels.risk(result.riskLevel), identifier: "exec-result-risk")
            if result.riskUnclassified == true {
                Label(L("风险分类未识别当前语言"), systemImage: "questionmark.circle")
                    .font(.caption).foregroundStyle(.orange)
            }
            Spacer(minLength: 0)
        }
        .textSelection(.enabled)
    }

    private func metadata(_ label: String, _ value: String, identifier: String,
                          help: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.medium)).monospacedDigit()
                .help(help ?? "")
                .accessibilityIdentifier(identifier)
        }
    }
}

// MARK: - Batch mode

private struct ExecutionBatchPane: View {
    @Bindable var model: ExecutionModel
    let workspace: Workspace
    @State private var backgroundSubmission: TaskSubmission?
    @State private var showingTargets = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(L("批量执行")).font(.title3.weight(.semibold))
                    Text(L("目标 \(model.selectedBatchTargets.count) 台"))
                        .font(.callout).foregroundStyle(.secondary)
                        .accessibilityIdentifier("exec-batch-target-count")
                    Text(L("目标类型：\(L("SSH 主机"))"))
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("exec-batch-target-scope")
                    Spacer()
                }
                commandEditor
                if !model.selectedBatchTargets.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            Text(L("实际目标：")).font(.caption).foregroundStyle(.secondary)
                            ForEach(model.selectedBatchTargets, id: \.self) { host in
                                Text(host).font(.caption.monospaced())
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(.quaternary, in: Capsule())
                            }
                        }
                    }
                    .accessibilityIdentifier("exec-batch-targets")
                }
                ExecutionRiskPanel(risk: model.batchRisk, force: model.force,
                                   isLocal: false, title: L("批量风险与策略"))
                if let error = model.batchFormError ?? model.executionServiceChange {
                    Text(error).font(.callout).foregroundStyle(.red)
                        .accessibilityIdentifier("exec-batch-form-error")
                }
                batchTargetReview
                HStack(spacing: 10) {
                    Button {
                        model.runBatch()
                    } label: {
                        Label(runTitle, systemImage: "play.fill").frame(minWidth: 110)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: [.command])
                    .disabled(!model.canRunBatch)
                    .help(L("按提交时冻结的目标和命令发送一次批量执行请求（⌘↩）"))
                    .accessibilityIdentifier("exec-batch-run")
                    if workspace.supportsShared("exec.multi_tasks") {
                        Button(L("后台执行…")) {
                            if model.canRunBatch, let request = try? model.makeBatchRequest(),
                               let revision = workspace.hostRevision, request.strategy == nil, request.changeId == nil {
                                let routes = request.hosts.compactMap { workspace.sharedHostRoute($0) }
                                if routes.count == request.hosts.count {
                                    backgroundSubmission = .batch(request, UUID(), revision, routes)
                                }
                            }
                        }
                        .disabled(!(model.canRunBatch) || (try? model.makeBatchRequest().strategy) != nil || (try? model.makeBatchRequest().changeId) != nil ||
                            model.selectedBatchTargets.contains { workspace.sharedHostRoute($0) == nil })
                        .tint(model.paletteBatchAction == .background ? Color.accentColor : nil)
                        .accessibilityIdentifier("exec-batch-background")
                    }
                    if model.batchBusy { ProgressView().controlSize(.small) }
                    Text(L("提交时冻结目标和命令；之后修改选择只影响下一次执行。"))
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(L("高级选项 \(model.showAdvanced ? "▲" : "▼")")) { model.showAdvanced.toggle() }
                        .buttonStyle(.borderless).font(.caption)
                        .accessibilityIdentifier("exec-batch-advanced-toggle")
                }
                if model.showAdvanced { advancedFields }
                if let run = model.batchRun {
                    ApprovalBanner(model: model, trace: run.trace, phase: run.phase, targets: run.targets)
                }
                BatchResultView(model: model)
            }
            .padding(14)
        }
        .sheet(item: $backgroundSubmission) { submission in
            SharedTasksView(workspace: workspace, submission: submission)
                .frame(width: 620, height: 510)
                .overlay(alignment: .topTrailing) {
                    Button(L("关闭")) { backgroundSubmission = nil }
                        .padding(.trailing, 90).padding(.top, 9)
                }
        }
    }

    @ViewBuilder private var batchTargetReview: some View {
        let targets = model.selectedBatchTargets
        let hidden = Set(model.hiddenBatchTargets)
        if !targets.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if !hidden.isEmpty {
                    Label(L("将执行 \(targets.count) 台，其中 \(hidden.count) 台被筛选隐藏。"),
                          systemImage: "line.3.horizontal.decrease.circle")
                        .font(.callout.weight(.medium)).foregroundStyle(.orange)
                        .accessibilityIdentifier("exec-batch-hidden-count")
                }
                if model.batchSelectionNeedsReview {
                    Text(L("已保留上次的目标，请确认后再执行。"))
                        .font(.callout).foregroundStyle(.orange)
                        .accessibilityIdentifier("exec-batch-reopen-review")
                }
                HStack(spacing: 8) {
                    Button(L("查看全部目标")) { showingTargets.toggle() }
                        .accessibilityIdentifier("exec-batch-view-all")
                        .popover(isPresented: $showingTargets, arrowEdge: .bottom) {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(targets, id: \.self) { host in
                                        HStack {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(host).font(.callout.monospaced())
                                                if let profile = model.executionRoute(host)?.profiles.first {
                                                    Text(profile.executionEndpoint).font(.caption).foregroundStyle(.secondary)
                                                }
                                            }
                                            Spacer()
                                            if hidden.contains(host) {
                                                Text(L("被筛选隐藏")).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        .accessibilityElement(children: .combine)
                                        .accessibilityIdentifier("exec-batch-review-host-\(host)")
                                    }
                                }
                                .padding(12)
                            }
                            .frame(width: 300, height: CGFloat(min(targets.count, 10)) * 40 + 24)
                            .accessibilityIdentifier("exec-batch-review-targets")
                        }
                    if !hidden.isEmpty {
                        Button(L("仅保留可见目标")) { model.keepVisibleBatchTargets() }
                            .accessibilityIdentifier("exec-batch-keep-visible")
                    }
                    if model.batchTargetsNeedConfirmation {
                        Button(L("确认这 \(targets.count) 台目标")) { model.confirmBatchTargets() }
                            .accessibilityIdentifier("exec-batch-confirm-targets")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private var runTitle: String {
        if model.batchRun?.phase == .awaitingApproval { return L("已提交，预计需要审批…") }
        if model.batchBusy { return L("正在执行…") }
        let count = model.selectedBatchTargets.count
        return count == 0 ? L("执行批量命令") : L("在 \(count) 台主机执行")
    }

    private var commandEditor: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(L("命令")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(L("在所选每台 SSH 主机执行同一命令")).font(.caption2).foregroundStyle(.tertiary)
                Spacer()
            }
            ZStack(alignment: .topLeading) {
                CommandTextEditor(
                    text: Binding(get: { model.batchCommand }, set: { model.setBatchCommand($0) }),
                    identifier: "exec-batch-command",
                    focusNonce: model.focusCommandNonce,
                    onSubmit: { model.runBatch() }
                )
                .frame(height: 100)
                if model.batchCommand.isEmpty {
                    Text(L("输入批量命令…"))
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 11).padding(.vertical, 9)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private var advancedFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForceField(model: model)
            HStack(spacing: 12) {
                LabeledField(L("超时（秒）")) {
                    TextField(L("默认 60"), text: Binding(get: { model.batchTimeoutText },
                                                        set: { model.setBatchTimeoutText($0) }))
                        .accessibilityIdentifier("exec-batch-timeout")
                }
                LabeledField(L("并发数（空/0 不限）")) {
                    TextField(L("并发"), text: Binding(get: { model.concurrencyText },
                                                     set: { model.concurrencyText = $0 }))
                        .accessibilityIdentifier("exec-concurrency")
                }
                LabeledField(L("批次大小")) {
                    TextField(L("0=整批"), text: Binding(get: { model.batchSizeText },
                                                        set: { model.batchSizeText = $0 }))
                        .accessibilityIdentifier("exec-batch-size")
                }
            }
            HStack(spacing: 12) {
                LabeledField(L("最大失败数（0 不早停）")) {
                    TextField(L("0=不早停"), text: Binding(get: { model.maxFailuresText },
                                                          set: { model.maxFailuresText = $0 }))
                        .accessibilityIdentifier("exec-max-failures")
                }
                LabeledField(L("批次间隔（秒）")) {
                    TextField(L("0=无间隔"), text: Binding(get: { model.pauseBetweenBatchesText },
                                                          set: { model.pauseBetweenBatchesText = $0 }))
                        .accessibilityIdentifier("exec-batch-pause")
                }
            }
            LabeledField(L("原因（reason）")) {
                TextField(L("可选"), text: Binding(get: { model.reasonText }, set: { model.reasonText = $0 }))
                    .accessibilityIdentifier("exec-batch-reason")
            }
            LabeledField(L("变更编号（change_id）")) {
                TextField(L("可选"), text: Binding(get: { model.changeIdText }, set: { model.changeIdText = $0 }))
                    .accessibilityIdentifier("exec-batch-change-id")
            }
            Text(L("每台主机使用同一条命令。要提供输入或单独限制输出，请使用单机执行。"))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct BatchResultView: View {
    @Bindable var model: ExecutionModel
    @State private var showFrozenTargets = false

    var body: some View {
        if let run = model.batchRun {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(L("批量结果")).font(.headline)
                    ExecutionPhaseBadge(phase: run.phase)
                    Spacer()
                }
                ExecutionRunMetadata(trace: run.trace, startedAt: run.startedAt,
                                     reference: run.trace.batchReference(id: run.id, targets: run.targets),
                                     identifier: "exec-batch-run")
                frozenTargets(run)
                if run.targets != model.selectedBatchTargets || run.request.command != model.batchCommand
                    || run.trace.service != model.executionBinding {
                    Text(L("当前草稿与这次提交不同。"))
                        .font(.caption).foregroundStyle(.orange)
                        .accessibilityIdentifier("exec-batch-result-stale")
                }
                Text(L("命令：\(run.request.command)"))
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                    .lineLimit(2).textSelection(.enabled)
                if run.phase.isActive {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(run.phase == .awaitingApproval
                             ? L("请求已提交，预计需要审批。")
                             : L("正在等待批量执行结果…关闭窗口只取消本地等待，不终止远端进程。"))
                            .font(.callout)
                    }
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quinary, in: RoundedRectangle(cornerRadius: 8))
                }
                if let detail = run.phase.workbenchDetail, !run.phase.isActive {
                    Text(detail).font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("exec-batch-error")
                }
                if let response = run.response {
                    summary(response)
                    Picker(L("结果视图"), selection: Binding(get: { model.batchResultTab },
                                                          set: { model.setBatchResultTab($0) })) {
                        ForEach(BatchResultTab.allCases) { tab in
                            Text(tab.title).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    .accessibilityIdentifier("exec-batch-tabs")
                    switch model.batchResultTab {
                    case .all, .failed:
                        BatchRowsView(model: model, failedOnly: model.batchResultTab == .failed)
                    case .compare:
                        BatchCompareView(comparison: model.batchComparison,
                                         baseline: Binding(get: { model.batchBaselineHost },
                                                           set: { model.setBatchBaselineHost($0) }))
                    }
                } else if let details = run.failureTechnicalDetails {
                    WorkbenchTechnicalDetails(text: details, identifier: "exec-batch-rpc-error")
                }
                if let evidence = run.failureEvidence { ExecutionFailureEvidenceView(evidence: evidence) }
            }
            .padding(12)
            .background(.quinary.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("exec-batch-results")
        } else {
            ContentUnavailableView(L("尚未运行批量执行"), systemImage: "square.stack.3d.up",
                                   description: Text(L("在左侧多选主机，输入一条命令并点击「执行批量命令」。风险预览不会执行任何命令。")))
                .frame(maxWidth: .infinity, minHeight: 150)
                .accessibilityIdentifier("exec-batch-empty")
        }
    }

    private func frozenTargets(_ run: BatchRun) -> some View {
        DisclosureGroup(isExpanded: $showFrozenTargets) {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(run.targets, id: \.self) { host in
                    if let profile = run.trace.routes[host]?.profiles.first {
                        Text(L("\(host) · \(profile.executionEndpoint)"))
                    } else {
                        Text(host)
                    }
                }
            }
            .textSelection(.enabled)
        } label: {
            Text(L("冻结目标：\(run.targets.count) 台 SSH 主机"))
                .accessibilityIdentifier("exec-batch-frozen-targets")
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    private func summary(_ response: ExecMultiBatchResult) -> some View {
        let outcomes = model.batchRows.map(ExecutionBatchEvidence.Outcome.init)
        let failed = outcomes.filter(\.hasNonZeroExit).count
        let notExecuted = outcomes.filter { $0 == .notExecuted }.count
        let unknown = outcomes.filter(\.isUnknown).count
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                summaryItem(L("主机"), "\(response.totalHosts)", "exec-batch-total")
                summaryItem(L("成功"), "\(model.batchCommandSuccesses)", "exec-batch-successful", color: .green)
                summaryItem(L("非零退出"), "\(failed)", "exec-batch-failed", color: failed > 0 ? .red : .secondary)
                summaryItem(L("未执行"), "\(notExecuted)", "exec-batch-not-executed")
                summaryItem(L("结果待核对"), "\(unknown)", "exec-batch-unknown")
                summaryItem(L("跳过"), "\(response.skipped)", "exec-batch-skipped")
                summaryItem(L("批次"), "\(response.batchesExecuted)", "exec-batch-batches")
                summaryItem(L("耗时"), "\(response.totalDurationMs) ms", "exec-batch-duration")
                Spacer()
            }
            if response.stoppedEarly {
                Label(L("已达到批量失败上限。"), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("exec-batch-stopped-early")
            }
            Text(unknown > 0
                 ? L("逐台查看退出码、输出和派发状态。结果待核对的目标请先在原服务检查。")
                 : L("仅退出码为 0 计为成功。"))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("exec-batch-daemon-summary")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("exec-batch-summary")
    }

    private func summaryItem(_ label: String, _ value: String, _ identifier: String,
                             color: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.semibold)).monospacedDigit().foregroundStyle(color)
                .accessibilityIdentifier(identifier)
        }
    }
}

private struct BatchRowsView: View {
    @Bindable var model: ExecutionModel
    let failedOnly: Bool
    @State private var copied = false

    private var rows: [BatchResultRow] {
        model.batchRows(failedOnly: failedOnly)
    }

    private var selected: BatchResultRow? {
        if let active = model.batchActiveHost, let found = rows.first(where: { $0.host == active }) {
            return found
        }
        return rows.first
    }

    var body: some View {
        if rows.isEmpty {
            Text(failedOnly ? L("没有失败项。") : L("没有结果。"))
                .font(.callout).foregroundStyle(.secondary)
                .padding(8)
                .accessibilityIdentifier(failedOnly ? "exec-batch-no-failed" : "exec-batch-no-rows")
        } else {
            HStack(alignment: .top, spacing: 10) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(rows) { row in
                            rowButton(row)
                        }
                    }
                    .padding(2)
                }
                .frame(width: 220)
                .accessibilityIdentifier("exec-batch-row-list")
                Divider()
                if let row = selected, let run = model.batchRun {
                    BatchRowDetail(row: row, reference: run.trace.reference(id: run.id, host: row.host),
                                   copied: $copied)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(L("选择左侧主机查看结果")).foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 180)
        }
    }

    private func rowButton(_ row: BatchResultRow) -> some View {
        let selected = selected?.host == row.host
        let outcome = ExecutionBatchEvidence.Outcome(row)
        return Button {
            model.setBatchActiveHost(row.host)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: outcome.symbol)
                    .foregroundStyle(outcome.color)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.host).fontWeight(.medium).lineLimit(1)
                    Text(outcome.title).font(.caption2).foregroundStyle(outcome.color).lineLimit(1)
                }
                Spacer(minLength: 0)
                if let result = row.result, result.isTruncated {
                    Image(systemName: "scissors").font(.caption2).foregroundStyle(.orange)
                        .help(L("输出已截断"))
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.accentColor.opacity(0.16) : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("exec-batch-row-\(row.host)")
        .accessibilityLabel(L("\(row.host)，\(outcome.title)"))
    }
}

private extension ExecutionBatchEvidence.Outcome {
    var title: String {
        switch self {
        case .success: ResultFailureKind.none.title
        case .nonZeroExit(let code): ResultFailureKind.commandExit(code).title
        case .notExecuted: L("未执行")
        case .noExitCode: ResultFailureKind.missingExitCode.title
        case .unknown: L("执行结果未知")
        }
    }

    var symbol: String {
        switch self {
        case .success: "checkmark.circle.fill"
        case .notExecuted: "forward.end"
        case .nonZeroExit: "xmark.octagon.fill"
        case .noExitCode, .unknown: "questionmark.circle"
        }
    }

    var color: Color {
        switch self {
        case .success: .green
        case .notExecuted: .secondary
        case .nonZeroExit: .red
        case .noExitCode, .unknown: .orange
        }
    }

    var nextStep: String? {
        switch self {
        case .success: nil
        case .notExecuted: L("确认未执行。请查看原因，修正后可手动提交。")
        case .nonZeroExit: L("请查看退出码和输出，确认目标状态后再决定下一步。")
        case .noExitCode, .unknown: L("请在原服务核对审计和目标状态，再决定是否另行提交。")
        }
    }
}

private struct BatchRowDetail: View {
    let row: BatchResultRow
    let reference: AgentOperationReference
    @Binding var copied: Bool

    private var outcome: ExecutionBatchEvidence.Outcome { .init(row) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(row.host).font(.headline)
                Text(outcome.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(outcome.color)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(outcome.color.opacity(0.14), in: Capsule())
                    .accessibilityIdentifier("exec-batch-row-detail-status")
                Spacer()
                AgentReferenceButton(reference: reference, identifier: "exec-batch-row-copy-local-run")
                if row.result != nil {
                    Button(copied ? L("已复制") : L("复制结果")) {
                        copyToPasteboard(ExecutionModel.copyText(for: row))
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                    }
                    .accessibilityIdentifier("exec-batch-copy")
                    if let result = row.result {
                        Text(L("\(result.durationMs) ms · 退出码 \(result.exitCode.map(String.init) ?? L("空"))"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if row.skipped {
                Label(L("批量策略跳过了此目标。"), systemImage: "forward.end").foregroundStyle(.secondary)
            } else if row.missing || (row.result == nil && row.error == nil) {
                Label(L("这台主机的执行结果未知。"), systemImage: "questionmark.circle")
                    .font(.callout).foregroundStyle(.orange)
                    .accessibilityIdentifier("exec-batch-row-missing")
            } else if let error = row.error, row.result == nil {
                Label(outcome == .notExecuted ? L("命令尚未派发。") : L("未能确认这台主机的命令结果。"),
                      systemImage: outcome.symbol)
                    .font(.callout).foregroundStyle(outcome.color)
                    .accessibilityIdentifier("exec-batch-row-network-error")
                WorkbenchTechnicalDetails(
                    text: ExecutionModel.failureTechnicalDetails(
                        targets: [row.host], error: error, evidence: row.failureEvidence),
                    identifier: "exec-batch-row-technical")
                if let evidence = row.failureEvidence {
                    ExecutionFailureEvidenceView(evidence: evidence)
                } else {
                    Text(L("网络/执行错误：命令可能尚未运行或连接中断；与命令以非零退出码结束不同。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if let result = row.result {
                if let code = result.exitCode, code != 0 {
                    Label(L("命令已执行，以非零退出码 \(code) 结束。"), systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange)
                        .accessibilityIdentifier("exec-batch-row-command-failure")
                } else if result.exitCode == nil {
                    Label(L("没有收到退出码，无法确认命令是否成功。"), systemImage: "questionmark.circle")
                        .font(.callout).foregroundStyle(.orange)
                        .accessibilityIdentifier("exec-batch-row-no-exit")
                }
                if result.isTruncated {
                    Label(L("输出已截断：丢弃中间 \(result.droppedBytes) 字节；不能宣称完整一致。"), systemImage: "scissors")
                        .font(.callout).foregroundStyle(.orange)
                        .accessibilityIdentifier("exec-batch-row-truncated")
                }
                OutputBlock(title: L("标准输出（stdout）"), text: result.stdout, identifier: "exec-batch-stdout")
                OutputBlock(title: L("标准错误（stderr）"), text: result.stderr, identifier: "exec-batch-stderr")
            }
            if let nextStep = outcome.nextStep {
                Text(nextStep).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("exec-batch-row-next-step")
            }
            if let result = row.result {
                Text(L("风险：\(ReviewLabels.risk(result.riskLevel))"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("exec-batch-detail")
    }
}

private struct BatchCompareView: View {
    let comparison: BatchComparison
    @Binding var baseline: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(L("基准主机")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Picker(L("基准主机"), selection: Binding(get: { comparison.baseline ?? baseline ?? "" },
                                                     set: { baseline = $0.isEmpty ? nil : $0 })) {
                    ForEach(comparison.comparisons) { item in
                        Text(item.host).tag(item.host)
                    }
                }
                .labelsHidden().frame(width: 160)
                .accessibilityIdentifier("exec-diff-baseline")
                if comparison.comparisons.contains(where: { $0.truncated }) {
                    Label(L("有输出被截断，不能判定完整一致"), systemImage: "scissors")
                        .font(.caption).foregroundStyle(.orange)
                        .accessibilityIdentifier("exec-diff-truncated")
                }
                Spacer()
            }
            if comparison.groups.contains(where: { $0.hosts.count > 1 }) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L("结果分组")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(comparison.groups) { group in
                        HStack(spacing: 6) {
                            Image(systemName: group.isErrorGroup ? "exclamationmark.triangle" : "equal.circle")
                                .foregroundStyle(group.isErrorGroup ? .red : .secondary)
                            Text(group.hosts.joined(separator: L("、")))
                                .font(.caption.monospaced())
                            if let code = group.exitCode {
                                Text(L("退出码 \(code)")).font(.caption2).foregroundStyle(.secondary)
                            }
                            if group.truncated {
                                Text(L("（输出截断）")).font(.caption2).foregroundStyle(.orange)
                            }
                            if group.isErrorGroup {
                                Text(L("错误项（未归为相同输出）")).font(.caption2).foregroundStyle(.red)
                            }
                        }
                        .accessibilityIdentifier("exec-diff-group-\(group.id)")
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quinary, in: RoundedRectangle(cornerRadius: 6))
            }
            Text(L("比较本次已收到的结果，不会再次执行命令。"))
                .font(.caption2).foregroundStyle(.tertiary)
            ForEach(comparison.comparisons) { item in
                if item.status != .baseline {
                    HostComparisonCard(item: item)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("exec-diff")
    }
}

private struct HostComparisonCard: View {
    let item: HostComparison

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text(item.host).fontWeight(.semibold)
                Text(item.status.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(statusColor)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(statusColor.opacity(0.14), in: Capsule())
                    .accessibilityIdentifier("exec-diff-status-\(item.host)")
                if let code = item.result?.exitCode {
                    Text(L("退出码 \(code)")).font(.caption).foregroundStyle(.secondary)
                }
                if item.truncated {
                    Text(L("输出截断")).font(.caption).foregroundStyle(.orange)
                }
                Spacer()
            }
            if item.status == .error {
                Label(item.error ?? L("网络/执行错误"), systemImage: "wifi.exclamationmark")
                    .font(.callout).foregroundStyle(.red)
                    .textSelection(.enabled)
                Text(L("错误主机没有可比较输出，未与空输出混为一谈。"))
                    .font(.caption2).foregroundStyle(.secondary)
            } else if item.status == .missing {
                Label(L("这台主机的执行结果未知。"), systemImage: "questionmark.circle")
                    .font(.callout).foregroundStyle(.orange)
            } else if item.status == .baselineUnavailable {
                Label(L("基准主机没有有效结果，无法与它比较输出；下方仅在存在输出时显示。"), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            } else if let result = item.result {
                if item.exitCodeDiffers {
                    Label(L("退出码不同：基准 \(item.baselineExitCode.map(String.init) ?? L("空")) → \(result.exitCode.map(String.init) ?? L("空"))"), systemImage: "arrow.left.arrow.right")
                        .font(.caption).foregroundStyle(.orange)
                        .accessibilityIdentifier("exec-diff-exit-\(item.host)")
                }
                if case .commandExit(let code) = failure(result) {
                    Text(L("该主机命令以非零退出码 \(code) 结束（命令失败）。"))
                        .font(.caption).foregroundStyle(.orange)
                }
                diffSection(title: L("标准输出差异"), diff: item.stdoutDiff,
                            identifier: "exec-diff-stdout-\(item.host)", anyContent: !result.stdout.isEmpty)
                diffSection(title: L("标准错误差异"), diff: item.stderrDiff,
                            identifier: "exec-diff-stderr-\(item.host)", anyContent: !result.stderr.isEmpty)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quinary.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("exec-diff-host-\(item.host)")
    }

    private func failure(_ result: ExecResult) -> ResultFailureKind {
        if let code = result.exitCode { return code == 0 ? .none : .commandExit(code) }
        return .missingExitCode
    }

    private var statusColor: Color {
        switch item.status {
        case .baseline, .identical: .green
        case .sameButTruncated: .orange
        case .exitCodeDiffers, .stdoutDiffers, .stderrDiffers, .multipleDiffs: .orange
        case .error, .missing, .baselineUnavailable: .red
        }
    }

    @ViewBuilder private func diffSection(title: String, diff: LineDiff?, identifier: String,
                                          anyContent: Bool) -> some View {
        if let diff {
            if diff.identical {
                if anyContent || !diff.lines.isEmpty {
                    Text(L("\(title)：相同（\(diff.sameCount) 行）"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text(L("保留 \(diff.sameCount) · 仅基准 \(diff.oldOnlyCount) · 仅该主机 \(diff.newOnlyCount)"))
                            .font(.caption2).foregroundStyle(.secondary)
                        if diff.approximate {
                            Text(L("输出较大，仅显示首尾差异摘要")).font(.caption2).foregroundStyle(.orange)
                        }
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(diff.lines) { line in
                                Text(prefix(line.kind) + line.text)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(lineColor(line.kind))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(lineBackground(line.kind))
                            }
                        }
                    }
                    .frame(maxHeight: 170)
                    .background(.background.opacity(0.55), in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.quaternary))
                    .accessibilityIdentifier(identifier)
                }
            }
        }
    }

    private func prefix(_ kind: DiffLineKind) -> String {
        switch kind {
        case .same: "  "
        case .removed: "- "
        case .added: "+ "
        }
    }

    private func lineColor(_ kind: DiffLineKind) -> Color {
        switch kind {
        case .same: .secondary
        case .removed: .red
        case .added: .green
        }
    }

    private func lineBackground(_ kind: DiffLineKind) -> Color {
        switch kind {
        case .same: .clear
        case .removed: Color.red.opacity(0.10)
        case .added: Color.green.opacity(0.10)
        }
    }
}

// MARK: - Ping mode

private struct ExecutionPingPane: View {
    @Bindable var model: ExecutionModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(L("连通性检查")).font(.title3.weight(.semibold))
                    Text(L("已选 \(model.selectedPingTargets.count) 台")).font(.callout).foregroundStyle(.secondary)
                        .accessibilityIdentifier("exec-ping-selected")
                    Spacer()
                }
                Text(L("检查当前服务能否通过 SSH 连接所选主机，不会在主机上运行命令。"))
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("exec-ping-intro")
                WorkbenchTechnicalDetails(text: "POST /ping · ssh_connect", identifier: "exec-ping-technical")
                HStack(spacing: 10) {
                    LabeledField(L("超时（秒）")) {
                        TextField(L("默认 5"), text: Binding(get: { model.pingTimeoutText },
                                                           set: { model.setPingTimeoutText($0) }))
                            .frame(width: 80)
                            .accessibilityIdentifier("exec-ping-timeout")
                    }
                    Button {
                        model.runPing()
                    } label: {
                        Label(L("检查所选"), systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.pingBusy || model.selectedPingTargets.isEmpty)
                    .accessibilityIdentifier("exec-ping-run")
                    Button(L("检查全部 SSH 主机")) {
                        model.runPing(hosts: model.hosts.map(\.name))
                    }
                    .disabled(model.pingBusy || model.hosts.isEmpty)
                    .accessibilityIdentifier("exec-ping-all")
                    Button(L("重新检查")) { model.recheckPing() }
                        .disabled(model.pingBusy || model.pingLastHosts.isEmpty)
                        .accessibilityIdentifier("exec-ping-again")
                    Spacer()
                    Toggle(L("仅显示异常目标"), isOn: Binding(get: { model.pingProblemsOnly },
                                                           set: { model.pingProblemsOnly = $0 }))
                        .toggleStyle(.checkbox)
                        .disabled(model.pingResults.isEmpty)
                        .accessibilityIdentifier("exec-ping-problems")
                }
                .textFieldStyle(.roundedBorder)
                if let message = model.pingFormError ?? model.pingError.map({ _ in L("无法读取连通性检查结果。") }) {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("exec-ping-error")
                }
                if let error = model.pingError {
                    WorkbenchTechnicalDetails(
                        text: ExecutionModel.failureTechnicalDetails(targets: model.pingLastHosts, error: error),
                        identifier: "exec-ping-error-technical")
                }
                if model.pingBusy {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(L("正在通过 SSH 连接检查 \(model.pingLastHosts.count) 台主机…"))
                            .font(.callout)
                    }
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quinary, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityIdentifier("exec-ping-progress")
                }
                if !model.pingLastHosts.isEmpty, model.pingPhase != .idle {
                    HStack(spacing: 8) {
                        ExecutionPhaseBadge(phase: model.pingPhase)
                        if !model.pingResults.isEmpty {
                            Text(L("可达 \(model.pingResults.values.filter(\.reachable).count) · 不可达 \(model.pingFailingCount)"))
                                .font(.callout).foregroundStyle(.secondary)
                                .accessibilityIdentifier("exec-ping-summary")
                        }
                    }
                }
                pingList
            }
            .padding(14)
        }
    }

    @ViewBuilder private var pingList: some View {
        if model.pingResults.isEmpty && model.pingLastHosts.isEmpty {
            ContentUnavailableView(L("尚未检查连通性"), systemImage: "dot.radiowaves.left.and.right",
                                   description: Text(L("在左侧勾选主机，再点击「检查所选」。")))
                .frame(maxWidth: .infinity, minHeight: 170)
                .accessibilityIdentifier("exec-ping-empty")
        } else if !model.pingLastHosts.isEmpty {
            let hosts = model.visiblePingHosts
            if hosts.isEmpty {
                Text(model.pingProblemsOnly ? L("没有异常目标。") : L("没有检查结果。"))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("exec-ping-none")
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(hosts, id: \.self) { host in
                        pingRow(host)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("exec-ping-results")
            }
        }
    }

    private func pingRow(_ host: String) -> some View {
        let result = model.pingResults[host]
        let reachable = result?.reachable == true
        let runID = model.pingRunID
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: result == nil ? "questionmark.circle" : (reachable ? "checkmark.circle.fill" : "xmark.octagon.fill"))
                    .foregroundStyle(result == nil ? Color.secondary : (reachable ? .green : .red))
                Text(host).fontWeight(.medium).frame(minWidth: 120, alignment: .leading)
                if let result {
                    Text(reachable ? L("可达") : L("不可达"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(reachable ? .green : .red)
                    if reachable, let latency = result.latencyMs {
                        Text("\(latency) ms").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                            .accessibilityIdentifier("exec-ping-latency-\(host)")
                    }
                } else {
                    Text(L("尚未返回结果")).font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if result != nil, let runID {
                    pingNavigationButton(host, runID: runID, openTerminal: false)
                    pingNavigationButton(host, runID: runID, openTerminal: true)
                }
                Button(L("重查")) { model.recheckPing(host: host, runID: runID) }
                    .buttonStyle(.borderless).font(.caption)
                    .disabled(model.pingBusy)
                    .accessibilityIdentifier("m12-ping-recheck-\(host)")
            }
            if let result, !reachable {
                let failure = SSHConnectionFailure(raw: result.error, traceID: result.traceId)
                HStack(alignment: .top, spacing: 8) {
                    SSHFailureSummary(failure: failure, identifier: "exec-ping-reason-\(host)")
                    Spacer(minLength: 0)
                    SSHFailureDetailsButton(failure: failure, identifier: "exec-ping-\(host)")
                        .controlSize(.small)
                }
            }
            if result != nil, let status = model.pingActionErrors[host]
                ?? model.pingNavigationRestriction(host, openTerminal: true) {
                Text(status).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("m12-ping-action-status-\(host)")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background((result == nil ? Color.secondary : (reachable ? Color.green : Color.red)).opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("exec-ping-result-\(host)")
    }

    private func pingNavigationButton(_ host: String, runID: UUID, openTerminal: Bool) -> some View {
        let label = openTerminal ? L("打开终端") : L("定位主机")
        return Button(label) {
            Task { await model.navigateToPingResult(host, runID: runID, openTerminal: openTerminal) }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(model.pingActionRequests[host] != nil
                  || model.pingNavigationRestriction(host, openTerminal: openTerminal) != nil)
        .accessibilityLabel("\(label) \(host)")
        .accessibilityIdentifier(openTerminal ? "m12-ping-terminal-\(host)" : "m12-ping-locate-\(host)")
    }
}
