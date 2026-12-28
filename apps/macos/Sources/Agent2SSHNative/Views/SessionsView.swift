import SwiftUI

/// The activity page's 会话 section: daemon persistent PTY sessions and resident
/// local shells, side by side with the event list and the tunnels section.
///
/// The one rule this view exists to honour: nothing here reads a persistent
/// session's output except an explicit, confirmed "读取一次". No selection
/// change, no appearance, no timer, no event and no cancellation sends a read.
struct SessionsView: View {
    let workspace: Workspace
    @Bindable var layout: LayoutPreferences
    var paletteDraftChanged: (Bool) -> Void = { _ in }
    @State private var kind = SessionKind.persistent
    @State private var query = ""
    @State private var selected: String?
    @State private var closing: CloseTarget?
    @State private var writeLine = ""
    @State private var statusMessage: String?
    @State private var creating = false
    @State private var createTarget = ""
    @State private var createReason = ""
    @State private var createChangeID = ""
    @State private var residentCommand = ""
    @State private var residentTimeout = "60"
    @State private var residentReason = ""
    @State private var residentChangeID = ""
    @State private var pendingNavigation: SessionNavigation?

    private var gateOpen: Bool { workspace.available && workspace.gate?.paused != true }
    private var interactionBlocked: Bool { store.busy || store.reading != nil || store.readPrompt != nil || closing != nil }
    private var hasPaletteDraft: Bool {
        creating || !writeLine.isEmpty || !residentCommand.isEmpty || residentTimeout != "60"
            || !residentReason.isEmpty || !residentChangeID.isEmpty || interactionBlocked
            || store.operationPrompt != nil
    }
    private var canPrepare: Bool { gateOpen && !interactionBlocked && store.operationPrompt == nil }

    private var store: SessionStore { workspace.sessions }

    private enum SessionKind: Hashable { case persistent, resident, occupancy, connections }

    private struct CloseTarget: Identifiable {
        let id: String
        let host: String
        let resident: Bool
        let revision: UUID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            countsSummary
            Divider()
            Picker("", selection: Binding(get: { kind }, set: { changeKind($0) })) {
                Text(L("持久终端")).tag(SessionKind.persistent)
                Text(L("常驻本机 Shell")).tag(SessionKind.resident)
                if workspace.hasSharedCapability("sessions.usage") {
                    Text(L("占用")).tag(SessionKind.occupancy)
                }
                if workspace.hasSharedCapability("connections.reconnect") {
                    Text(L("连接")).tag(SessionKind.connections)
                }
            }
            .pickerStyle(.segmented).labelsHidden()
            .padding(.horizontal, 12).padding(.vertical, 6)
            .accessibilityIdentifier("session-kind")
            if kind == .persistent || kind == .resident {
                actions
            }
            if let statusMessage {
                Text(statusMessage).font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled).padding(.horizontal, 12).padding(.vertical, 5)
                    .accessibilityIdentifier("session-status")
            }
            switch kind {
            case .persistent: persistentSection
            case .resident: residentSection
            case .occupancy: SessionOccupancyView(workspace: workspace)
            case .connections: ConnectionDiagnosticsView(workspace: workspace)
            }
            if let prompt = store.operationPrompt {
                Divider()
                operationConfirm(prompt)
            }
            if let prompt = store.readPrompt {
                Divider()
                readConfirm(prompt)
            }
            if let target = closing {
                Divider()
                closePrompt(target)
            }
        }
        .background(.background)
        .task(id: workspace.hostRevision) { store.load() }
        .onAppear { store.select(selected) }
        .onChange(of: selected, initial: true) { _, id in
            store.select(id)
            writeLine = ""
        }
        .onChange(of: store.selectedResidentId) { _, _ in
            residentCommand = ""
            residentTimeout = "60"
            residentReason = ""
            residentChangeID = ""
        }
        .onChange(of: workspace.hostRevision) { _, _ in
            if kind == .occupancy && !workspace.hasSharedCapability("sessions.usage") { changeKind(.persistent) }
            if kind == .connections && !workspace.hasSharedCapability("connections.reconnect") { changeKind(.persistent) }
            clearInteraction()
            pendingNavigation = nil
            selected = nil
            creating = false
            statusMessage = nil
        }
        .onChange(of: workspace.eventStreamOnline) { _, online in
            if !online { clearInteraction() }
        }
        .onChange(of: workspace.available) { _, available in
            if !available { clearInteraction() }
        }
        .onChange(of: workspace.gate?.paused) { _, paused in
            if paused == true { store.cancelOperation() }
        }
        .onChange(of: store.persistent) { _, rows in
            if let id = selected, !rows.contains(where: { $0.id == id }) { selected = nil }
            locatePending()
        }
        .onChange(of: store.resident) { _, _ in locatePending() }
        .onChange(of: store.persistentLoading) { _, _ in locatePending() }
        .onChange(of: store.residentLoading) { _, _ in locatePending() }
        .onChange(of: store.navigation, initial: true) { _, request in
            guard let request else { return }
            store.consumeNavigation(request)
            if let scope = request.paletteScope {
                guard scope.matches(workspace), workspace.remoteOperationsSupported,
                      ModuleNavigationInput.allowsNavigation() else { return }
                if hasPaletteDraft {
                    workspace.noteAction(L("请先处理当前会话草稿，再使用命令面板导航。"))
                    return
                }
            }
            navigate(request.target)
        }
        .onChange(of: hasPaletteDraft, initial: true) { _, active in paletteDraftChanged(active) }
        .onDisappear {
            paletteDraftChanged(false)
            clearInteraction()
            creating = false
            pendingNavigation = nil
        }
        .onExitCommand {
            if store.readPrompt != nil { store.cancelReadPrompt() }
            else if store.operationPrompt != nil { store.cancelOperation() }
            else if closing != nil { closing = nil }
            else { creating = false }
        }
    }

    private func clearInteraction() {
        store.closeDetail()
        store.clearSessionInteraction()
        writeLine = ""
        closing = nil
    }

    private func changeKind(_ target: SessionKind) {
        guard kind != target else { return }
        clearInteraction()
        selected = nil
        store.select(nil)
        creating = false
        statusMessage = nil
        pendingNavigation = nil
        kind = target
    }

    private func navigate(_ target: SessionNavigation) {
        switch target {
        case .persistent(let id):
            changeKind(.persistent)
            if let id { locate(.persistent(id: id)) }
        case .resident(let id):
            changeKind(.resident)
            if let id { locate(.resident(id: id)) }
        case .createPersistent(let host):
            changeKind(.persistent)
            beginCreation(host ?? "")
        case .occupancy:
            if workspace.hasSharedCapability("sessions.usage") { changeKind(.occupancy) }
        case .createResident(let environment):
            changeKind(.resident)
            beginCreation(environment ?? "local")
        }
    }

    private func locate(_ target: SessionNavigation) {
        query = ""
        creating = false
        pendingNavigation = target
        guard workspace.available else {
            statusMessage = L("本地服务离线，无法定位会话。")
            pendingNavigation = nil
            return
        }
        store.load()
    }

    private static func matchesID(_ stored: String, _ requested: String) -> Bool {
        if stored == requested { return true }
        guard let id = UUID(uuidString: requested) else { return false }
        return UUID(uuidString: stored) == id
    }

    private func locatePending() {
        switch pendingNavigation {
        case .persistent(let id?) where !store.persistentLoading:
            pendingNavigation = nil
            if store.persistentError == nil,
               let row = store.persistent.first(where: { Self.matchesID($0.id, id) }) {
                selected = row.id
                store.select(row.id)
                statusMessage = nil
            } else {
                statusMessage = store.persistentError?.text ?? SessionFailure.gone.text
            }
        case .resident(let id?) where !store.residentLoading:
            pendingNavigation = nil
            if store.residentError == nil,
               let row = store.resident.first(where: { Self.matchesID($0.id, id) }) {
                store.openDetail(row.id)
                statusMessage = nil
            } else {
                statusMessage = store.residentError?.text ?? SessionFailure.gone.text
            }
        default:
            break
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(L("会话")).font(.headline)
            if store.persistentLoading || store.residentLoading {
                ProgressView().controlSize(.mini)
            }
            Spacer()
            TextField(L("搜索主机或 ID"), text: $query)
                .textFieldStyle(.roundedBorder).font(.caption)
                .frame(minWidth: 90, idealWidth: 140, maxWidth: 190)
                .accessibilityIdentifier("session-search")
            Button(L("刷新"), systemImage: "arrow.clockwise") { store.load() }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
                .help(L("重新读取会话列表。不会读取任何输出。"))
                .accessibilityIdentifier("session-refresh")
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private var countsSummary: some View {
        let counts = SessionCounts.snapshot(workspace)
        return HStack(alignment: .top, spacing: 8) {
            countMetric(L("交互终端"), count: counts.interactiveTerminals,
                        explanation: L("本应用中已连接的终端面板。"), id: "interactive")
            countMetric(L("保持连接的主机"), count: counts.retainedHosts,
                        explanation: L("此服务中保持连接且状态正常的主机。"), id: "retained")
            countMetric(L("持久终端"), count: counts.persistentTerminals,
                        explanation: L("此服务中可由客户端再次附加的 SSH 终端会话。"), id: "persistent")
            countMetric(L("常驻本机 Shell"), count: counts.residentShells,
                        explanation: L("此服务记录的本机 Shell 会话。"), id: "resident")
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session-counts")
    }

    private func countMetric(_ title: String, count: Int?, explanation: String, id: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(count.map { $0.formatted() } ?? L("未知")).font(.callout.monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .help(explanation)
        // Keep adjacent metrics in distinct AX groups on macOS.
        .accessibilityElement(children: .contain)
        .accessibilityHint(Text(explanation))
        .accessibilityIdentifier("session-count-\(id)")
    }

    // MARK: - Persistent PTY

    @ViewBuilder private var persistentSection: some View {
        if let failure = store.persistentError {
            failureState(failure, retry: { store.load() })
        } else if workspace.available && store.persistentLoaded && !store.persistentLoading && store.persistent.isEmpty {
            persistentEmptyState
        } else if !store.persistent.isEmpty && filteredPersistent.isEmpty {
            emptyState(L("没有匹配的会话。"))
        } else {
            ScrollViewReader { scroll in
                List(selection: $selected) {
                    ForEach(filteredPersistent) { session in
                        persistentRow(session).tag(session.id).id(session.id)
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
                .accessibilityIdentifier("session-persistent-list")
                .onChange(of: selected) { _, id in
                    if let id { scroll.scrollTo(id) }
                }
            }
            detailForSelected
        }
    }

    private var persistentEmptyState: some View {
        emptyState(L("当前没有持久终端会话。")) {
            let canViewUsage = workspace.supportsShared("sessions.usage")
            Text(canViewUsage
                 ? L("这里列出单独创建的持久 SSH 终端。交互终端可在「占用」中查看。")
                 : L("这里列出单独创建的持久 SSH 终端。交互终端数量见上方。"))
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .accessibilityIdentifier("session-persistent-empty-explanation")
            if canViewUsage {
                Button(L("查看当前占用")) { navigate(.occupancy) }
                    .buttonStyle(.link).font(.caption)
                    .accessibilityIdentifier("session-view-occupancy")
            }
        }
    }

    private var filteredPersistent: [PersistentSession] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return store.persistent }
        return store.persistent.filter {
            $0.host.localizedStandardContains(needle) || $0.id.localizedStandardContains(needle)
        }
    }

    private func persistentRow(_ session: PersistentSession) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "terminal").font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(session.host).font(.callout)
                Text(session.id).font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 4)
            if let result = store.reads[session.id] {
                Text(result.isEmpty ? L("已读取 · 0 字节") : L("已读取 · \(result.bytes) 字节"))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(session.id, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc").font(.caption2)
            }
            .buttonStyle(.borderless)
            .help(L("复制会话 ID"))
            .accessibilityIdentifier("session-copy-\(session.id)")
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session-row-\(session.id)")
    }

    /// The selected session's panel: read-once, optional write, close.
    @ViewBuilder private var detailForSelected: some View {
        if let id = selected, let session = store.persistent.first(where: { $0.id == id }) {
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(session.host).font(.caption.weight(.semibold))
                    Text(shortID(session.id)).font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(L("读取一次")) {
                        // Only opens the consuming-read confirmation; the GET
                        // happens solely from the explicit confirm action.
                        store.requestRead(session.id, host: session.host)
                    }
                    .buttonStyle(.borderless).font(.caption)
                    .disabled(interactionBlocked || store.operationPrompt != nil)
                    .help(L("取走这个会话当前累积的输出。其他客户端可能因此读不到这部分内容。"))
                    .accessibilityIdentifier("session-read-once")
                    Button(L("关闭会话…")) {
                        requestClose(id: session.id, host: session.host, resident: false)
                    }
                    .buttonStyle(.borderless).font(.caption)
                    .disabled(interactionBlocked || store.operationPrompt != nil)
                    .accessibilityIdentifier("session-close")
                }
                readPanel(session)
                writePanel(session)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
    }

    @ViewBuilder private func readPanel(_ session: PersistentSession) -> some View {
        if store.reading == session.id {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(L("正在读取…")).font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("session-reading")
        } else if let result = store.reads[session.id] {
            VStack(alignment: .leading, spacing: 3) {
                if let failure = result.failure {
                    Label(failure.text, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                        .textSelection(.enabled)
                    if result.consumedUnknown {
                        // A transport failure may still have consumed the buffer.
                        Text(L("这次读取可能已经取走了输出，但没有收到回复。为避免重复取走，不会自动重试。"))
                            .font(.caption2).foregroundStyle(.secondary)
                            .accessibilityIdentifier("session-read-uncertain")
                    }
                } else if result.output.isEmpty {
                    Text(L("这次没有新的输出（0 字节）。"))
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("session-read-empty")
                } else {
                    Text(L("本次读取 \(result.bytes) 字节 · \(result.at.formatted(date: .omitted, time: .standard))"))
                        .font(.caption2).foregroundStyle(.secondary)
                    ScrollView {
                        Text(result.output)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 160)
                    .accessibilityIdentifier("session-read-output")
                }
            }
        } else {
            Text(L("选中不会读取输出。点「读取一次」并确认后才会取走这个会话当前累积的内容。"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("session-read-hint")
        }
    }

    @ViewBuilder private func writePanel(_ session: PersistentSession) -> some View {
        if store.writeEnabled == session.id {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    TextField(L("一行命令"), text: $writeLine)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                        .disabled(store.operationPrompt != nil || store.busy)
                        .accessibilityIdentifier("session-write-input")
                    Button(L("预览写入…")) { store.prepare(.writePersistent(session, line: writeLine)) }
                        .buttonStyle(.borderless).font(.caption)
                        .disabled(!canPrepare || writeLine.isEmpty || blocked(.persistent(session.id)))
                        .accessibilityIdentifier("session-write-submit")
                    Button(L("关闭写入")) {
                        store.cancelOperation(); store.disableWrite(); writeLine = ""
                    }
                    .buttonStyle(.borderless).font(.caption)
                    .accessibilityIdentifier("session-write-off")
                }
                Text(L("将写入共享会话 \(shortID(session.id))（主机 \(session.host)）。其他客户端也会看到这段输入。客户端会按持久终端协议恰好追加一个行结束符。提交成功只代表输入已被接受，不代表远端命令执行成功。"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Button(L("允许写入…")) {
                store.enableWrite(session.id); writeLine = ""
            }
            .buttonStyle(.borderless).font(.caption)
            .help(L("允许后才可以向这个会话提交一行命令。默认关闭，并绑定当前会话与本地服务实例。"))
            .disabled(!canPrepare)
            .accessibilityIdentifier("session-write-enable")
        }
        operationResult(.persistent(session.id))
    }

    // MARK: - Resident shells

    @ViewBuilder private var residentSection: some View {
        if let failure = store.residentError, store.resident.isEmpty {
            failureState(failure, retry: { store.load() })
        } else if workspace.available && store.residentLoaded && !store.residentLoading && store.resident.isEmpty {
            emptyState(L("当前没有常驻 Shell。"))
        } else if !store.resident.isEmpty && filteredResident.isEmpty {
            emptyState(L("没有匹配的会话。"))
        } else {
            ScrollViewReader { scroll in
                List(selection: Binding(
                    get: { store.selectedResidentId },
                    set: { id in
                        if let id, store.resident.contains(where: { $0.id == id }) {
                            store.openDetail(id)
                        } else {
                            store.closeDetail()
                        }
                    })) {
                    ForEach(filteredResident) { shell in
                        residentRow(shell).tag(shell.id).id(shell.id)
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
                .accessibilityIdentifier("session-resident-list")
                .onChange(of: store.selectedResidentId) { _, id in
                    if let id { scroll.scrollTo(id) }
                }
            }
            residentDetailPanel
        }
    }

    private var filteredResident: [ResidentSessionSummary] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return store.resident }
        return store.resident.filter {
            $0.host.localizedStandardContains(needle)
                || $0.label.localizedStandardContains(needle)
                || $0.id.localizedStandardContains(needle)
        }
    }

    private func residentRow(_ shell: ResidentSessionSummary) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(shell.dead ? Color.secondary : Color.green)
                .frame(width: 6, height: 6)
                .accessibilityLabel(shell.dead ? L("已退出") : L("存活"))
            VStack(alignment: .leading, spacing: 1) {
                Text(shell.label.isEmpty ? shell.environment : shell.label).font(.callout)
                Text("\(shell.environment) · \(shortID(shell.id))")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 4)
            if let idle = shell.idleSecs {
                Text(L("空闲 \(idle)s")).font(.caption2).foregroundStyle(.secondary)
            }
            Button {
                requestClose(id: shell.id, host: shell.environment, resident: true)
            } label: {
                Image(systemName: "xmark.circle").font(.caption2)
            }
            .buttonStyle(.borderless)
            .help(L("关闭这个常驻 Shell"))
            .disabled(!mayRequestResidentClose(shell.id))
            .accessibilityIdentifier("resident-close-\(shell.id)")
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("resident-row-\(shell.id)")
    }

    @ViewBuilder private var residentDetailPanel: some View {
        if let detail = store.residentDetail {
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(detail.label.isEmpty ? detail.environment : detail.label)
                        .font(.caption.weight(.semibold))
                    Text(shortID(detail.id))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                    if detail.dead {
                        Label(L("已退出"), systemImage: "bolt.slash").font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("resident-dead")
                    }
                    if store.residentPolling { ProgressView().controlSize(.mini) }
                    Spacer()
                    if let idle = detail.idleSecs {
                        Text(L("空闲 \(idle)s")).font(.caption2).foregroundStyle(.secondary)
                    }
                    Button(L("关闭会话…")) {
                        requestClose(id: detail.id, host: detail.environment, resident: true)
                    }
                    .buttonStyle(.borderless).font(.caption)
                    .disabled(!mayRequestResidentClose(detail.id))
                    .accessibilityIdentifier("resident-close")
                }
                if store.residentDetailStale, let failure = store.residentDetailError {
                    Label(L("显示的是上一次成功的快照：\(failure.text)"),
                          systemImage: "clock.arrow.circlepath")
                        .font(.caption2).foregroundStyle(.orange)
                        .accessibilityIdentifier("resident-stale")
                }
                if detail.truncated {
                    Text(L("输出已截断，中间丢弃约 \(detail.droppedBytes ?? 0) 字节。"))
                        .font(.caption2).foregroundStyle(.orange)
                        .accessibilityIdentifier("resident-truncated")
                }
                Text(L("缓冲快照 · 查询不取走输出"))
                    .font(.caption2).foregroundStyle(.secondary)
                if detail.output.isEmpty {
                    Text(L("这个常驻 Shell 的滚动缓冲当前为空。"))
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("resident-empty")
                } else {
                    ScrollView {
                        Text(detail.output)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 180)
                    .accessibilityIdentifier("resident-output")
                }
                if !detail.dead, let session = store.resident.first(where: { $0.id == detail.id }) {
                    residentCommandForm(session)
                }
                operationResult(.resident(detail.id))
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
        } else if let failure = store.residentDetailError {
            Label(failure.text, systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .accessibilityIdentifier("resident-detail-error")
        }
    }

    // MARK: - Shared chrome

    private func failureState(_ failure: SessionFailure, retry: @escaping () -> Void) -> some View {
        VStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle").font(.title3).foregroundStyle(.orange)
            Text(failure.text).font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .accessibilityIdentifier("session-failure")
            if failure != .routeMissing && failure != .notPermitted {
                Button(L("重试")) { retry() }.buttonStyle(.link).font(.caption)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func emptyState(_ text: String) -> some View {
        emptyState(text) { EmptyView() }
    }

    private func emptyState<Content: View>(_ text: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 6) {
            Image(systemName: "terminal").font(.title3).foregroundStyle(.tertiary)
            Text(text).font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .accessibilityIdentifier("session-empty")
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Consuming-read confirmation shown inline while the window itself stays
    /// usable. Cancel is the default action (Return) and Escape also cancels;
    /// only the destructive button sends the single `GET .../read`.
    private func readConfirm(_ prompt: SessionReadPrompt) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("读取一次会话输出？")).fontWeight(.semibold)
                Text(L("将取走会话 \(shortID(prompt.sessionId))（主机 \(prompt.host)）当前累积的共享输出缓冲，其他客户端可能之后无法再读取这部分内容。若回复丢失，不会自动重读。"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("session-read-warning")
            }
            Spacer(minLength: 4)
            Button(L("取消")) { store.cancelReadPrompt() }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("session-read-cancel")
            Button(L("读取一次（取走缓冲）"), role: .destructive) { store.confirmReadPrompt() }
                .buttonStyle(.bordered).tint(.red)
                .accessibilityIdentifier("session-read-confirm")
        }
        .padding(10)
        .background(.orange.opacity(0.10))
    }

    private func closePrompt(_ target: CloseTarget) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("关闭这个\(target.resident ? L("常驻 Shell") : L("持久终端"))？")).fontWeight(.semibold)
                Text("\(target.host) · \(target.id)")
                    .font(.system(.caption2, design: .monospaced))
                    .lineLimit(2).textSelection(.enabled)
                Text(target.resident
                     ? L("会结束这个本机 shell 及其正在运行的命令。其他客户端会失去这个会话。")
                     : L("会结束远端 PTY 及其中的进程。其他正在使用这个会话的客户端会断开。"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button(L("取消")) { closing = nil }
                .accessibilityIdentifier("session-close-cancel")
            Button(L("关闭"), role: .destructive) { performClose(target) }
                .buttonStyle(.bordered).tint(.red)
                .disabled(target.resident ? !store.mayCloseResident(target.id) || !gateOpen : store.busy)
                .accessibilityIdentifier("session-close-confirm")
        }
        .padding(10)
        .background(.orange.opacity(0.10))
    }

    private func mayRequestResidentClose(_ id: String) -> Bool {
        gateOpen && store.mayCloseResident(id) && store.operationPrompt == nil && closing == nil
    }

    private func requestClose(id: String, host: String, resident: Bool) {
        guard let revision = workspace.hostRevision,
              resident ? mayRequestResidentClose(id) : !interactionBlocked else { return }
        closing = CloseTarget(id: id, host: host, resident: resident, revision: revision)
    }

    private func performClose(_ target: CloseTarget) {
        guard closing?.id == target.id, workspace.hostRevision == target.revision else { return }
        closing = nil
        statusMessage = nil
        Task {
            let outcome = target.resident
                ? await store.close(resident: target.id, expectedRevision: target.revision)
                : await store.close(persistent: target.id, expectedRevision: target.revision)
            guard workspace.hostRevision == target.revision else { return }
            switch outcome {
            case .success:
                if !target.resident, selected == target.id { selected = nil }
                statusMessage = L("已关闭会话 \(target.id)。")
            case .failure(let failure):
                statusMessage = L("会话 \(target.id)：\(failure.text)")
            }
            store.refreshAfterClose()
        }
    }

    private func shortID(_ id: String) -> String {
        String(id.prefix(8))
    }
}

extension SessionsView {
    private var actions: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if kind == .persistent, store.persistentLoaded, store.persistentError != .routeMissing {
                    Button(L("新建持久终端…"), systemImage: "plus") { beginCreation(workspace.selected ?? "") }
                        .accessibilityIdentifier("session-create-persistent")
                        .disabled(!canPrepare)
                } else if kind == .resident, store.residentLoaded, store.residentError != .routeMissing {
                    Button(L("新建常驻 Shell…"), systemImage: "plus") { beginCreation("local") }
                        .accessibilityIdentifier("session-create-resident")
                        .disabled(!canPrepare)
                    if workspace.remoteServiceName == nil {
                        Button(L("一次性运行…")) { openOneShot() }
                            .accessibilityIdentifier("resident-one-shot")
                            .disabled(!workspace.available)
                    } else {
                        let request = RegisteredResidentOneShot(workspace)
                        Button(L("在所选服务一次性运行…")) {
                            if !workspace.execution.openRegisteredOneShot(request) {
                                statusMessage = L("执行目标已变化，或执行窗口已有需要处理的内容。")
                            }
                        }
                        .accessibilityIdentifier("remote-resident-one-shot")
                        .disabled(!request.matches(workspace) || interactionBlocked)
                    }
                }
                if workspace.gate?.paused == true {
                    Label(L("执行已暂停"), systemImage: "pause.circle").foregroundStyle(.orange)
                }
                Spacer()
                if let operation = store.operationInFlight {
                    ProgressView().controlSize(.mini)
                    Text(L("正在处理目标 \(operation.host)"))
                }
            }
            if creating { creationForm }
        }
        .font(.caption)
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private var isCreatingResident: Bool { kind == .resident }

    private var creationTargets: [(id: String, label: String)] {
        if isCreatingResident {
            let catalog = workspace.localEnvironments
            let rows = catalog.failure == nil ? catalog.selectable : []
            var targets = rows.map { (id: $0.id, label: $0.description.isEmpty ? $0.id : "\($0.id) · \($0.description)") }
            if catalog.environment(id: "local")?.isSelectable != false && !targets.contains(where: { $0.id == "local" }) {
                targets.insert((id: "local", label: workspace.remoteServiceName == nil
                                ? L("默认本机（local）") : L("服务默认环境（local）")), at: 0)
            }
            return targets
        }
        return workspace.hosts.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { (id: $0.name, label: "\($0.name) · \($0.host)") }
    }

    private var creationOperation: SessionOperation {
        isCreatingResident
            ? .openResident(.init(host: createTarget, reason: optional(createReason), changeId: optional(createChangeID)))
            : .openPersistent(host: createTarget)
    }

    private var hasCreationTarget: Bool { creationTargets.contains { $0.id == createTarget } }

    private func beginCreation(_ target: String) {
        guard canPrepare else {
            statusMessage = L("当前无法新建会话，请先核对连接、门禁或正在处理的操作。")
            return
        }
        statusMessage = nil
        creating = true
        createTarget = target
        createReason = ""
        createChangeID = ""
        if isCreatingResident { Task { await workspace.refreshLocalEnvironments() } }
    }

    private var creationForm: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker(isCreatingResident ? (workspace.remoteServiceName == nil ? L("本机环境") : L("服务环境"))
                       : L("SSH 主机"), selection: $createTarget) {
                    Text(L("请选择目标")).tag("")
                    if !createTarget.isEmpty && !hasCreationTarget {
                        Text(createTarget).tag(createTarget)
                    }
                    ForEach(creationTargets, id: \.id) { row in
                        Text(row.label).tag(row.id)
                    }
                }
                .accessibilityIdentifier("session-create-target")
                if isCreatingResident {
                    Button(L("刷新本机环境"), systemImage: "arrow.clockwise") {
                        Task { await workspace.refreshLocalEnvironments() }
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("session-create-refresh-environments")
                    .help(L("刷新本机环境"))
                }
            }
            .disabled(store.operationPrompt != nil || store.busy)
            if !createTarget.isEmpty && !hasCreationTarget {
                Text(L("预填的目标当前不可用，请重新选择。"))
                    .foregroundStyle(.orange).accessibilityIdentifier("session-create-target-unavailable")
            }
            if isCreatingResident {
                if let error = workspace.localEnvironments.failure {
                    Text(error).foregroundStyle(.secondary)
                }
                approvalFields(reason: $createReason, changeID: $createChangeID)
            }
            HStack {
                Spacer()
                Button(L("关闭表单")) { store.cancelOperation(); creating = false }
                    .accessibilityIdentifier("session-create-cancel")
                Button(L("预览创建…")) {
                    let route = workspace.remoteServiceName == nil || isCreatingResident ? nil :
                        workspace.sharedHostRoute(createTarget).map(RemoteEditorRoutePayload.init)
                    store.prepare(creationOperation, expectedRoute: route)
                }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canPrepare || !hasCreationTarget || !creationRouteAvailable
                              || blocked(creationOperation.target))
                    .accessibilityIdentifier("session-create-preview")
            }
            if !creationRouteAvailable {
                Text((isCreatingResident ? store.residentError : store.persistentError)?.text
                     ?? L("请先等待会话列表加载。"))
                    .foregroundStyle(.secondary)
            }
            operationResult(creationOperation.target)
        }
        .padding(8).background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
    }

    private var creationRouteAvailable: Bool {
        isCreatingResident ? store.residentLoaded && store.residentError != .routeMissing
            : store.persistentLoaded && store.persistentError != .routeMissing
    }

    private func openOneShot() {
        if let id = store.selectedResidentId,
           let shell = store.resident.first(where: { $0.id == id }) {
            workspace.execution.launch(target: shell.host == "local" ? .local : .namedEnvironment(shell.host))
        } else {
            workspace.execution.launch(target: .local)
        }
    }

    private func residentCommandForm(_ session: ResidentSessionSummary) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(L("在会话中执行 · \(session.host) · \(shortID(session.id))"))
                .font(.caption.weight(.semibold))
            TextEditor(text: $residentCommand)
                .font(.system(.caption, design: .monospaced))
                .frame(minHeight: 42, maxHeight: 65)
                .border(.secondary.opacity(0.3))
                .accessibilityLabel(L("常驻 Shell 命令"))
                .accessibilityIdentifier("resident-command-input")
            HStack {
                TextField(L("超时（秒）"), text: $residentTimeout)
                    .textFieldStyle(.roundedBorder).frame(width: 95)
                    .accessibilityIdentifier("resident-command-timeout")
                Text(L("超时会结束整个会话。"))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L("预览执行…")) {
                    let body = ResidentSessionExecBody(
                        command: residentCommand, timeoutSecs: commandTimeout,
                        reason: optional(residentReason), changeId: optional(residentChangeID))
                    store.prepare(.execResident(session, body))
                }
                .disabled(!canPrepare || residentCommand.isEmpty || commandTimeout == nil
                          || store.residentDetailStale || blocked(.resident(session.id)))
                .accessibilityIdentifier("resident-command-preview")
            }
            if commandTimeout == nil {
                Text(L("超时时间必须是 1–86400 之间的整数秒。")).foregroundStyle(.orange)
            }
            DisclosureGroup(L("审批信息")) {
                approvalFields(reason: $residentReason, changeID: $residentChangeID)
            }
        }
        .font(.caption)
        .disabled(store.operationPrompt != nil || store.busy)
    }

    private func approvalFields(reason: Binding<String>, changeID: Binding<String>) -> some View {
        HStack {
            TextField(L("原因（可选）"), text: reason)
                .accessibilityIdentifier("session-approval-reason")
            TextField(L("变更编号（可选）"), text: changeID)
                .accessibilityIdentifier("session-approval-change-id")
        }
        .textFieldStyle(.roundedBorder)
        .disabled(store.operationPrompt != nil || store.busy)
    }

    private var commandTimeout: Int? {
        guard let value = Int(residentTimeout.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...86_400).contains(value) else { return nil }
        return value
    }

    private func optional(_ text: String) -> String? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private func blocked(_ target: SessionOperation.Target) -> Bool {
        store.uncertainOperations.contains(target) || store.unsupportedRoutes.contains(target.route)
    }

    private func operationConfirm(_ prompt: SessionOperationPrompt) -> some View {
        let operation = prompt.operation
        let isCreation: Bool
        let sessionID: String?
        switch operation.target {
        case .newPersistent, .newResident: isCreation = true; sessionID = nil
        case .persistent(let id), .resident(let id): isCreation = false; sessionID = id
        }
        return VStack(alignment: .leading, spacing: 6) {
            Text(isCreation ? L("确认创建会话") : L("确认提交到会话"))
                .fontWeight(.semibold)
            Text([operation.host, sessionID].compactMap { $0 }.joined(separator: " · "))
                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            if !isCreation {
                output(operation.command, id: "session-command-preview-text", maxHeight: 78)
            }
            if let timeout = operation.timeoutSecs { Text(L("超时 \(timeout) 秒")) }
            if prompt.checking {
                ProgressView().controlSize(.mini).accessibilityLabel(L("正在读取命令预览"))
            }
            if let preview = prompt.preview { Text(preview).foregroundStyle(.secondary) }
            if let failure = prompt.failure {
                Label(failure.text, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).textSelection(.enabled)
            } else {
                Text(L("提交后如需审批，请在审批栏处理。"))
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(L("取消")) { store.cancelOperation() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("session-operation-cancel")
                Button(isCreation ? L("创建会话") : L("提交命令")) {
                    if store.confirmOperation(prompt.id), case .writePersistent = operation { writeLine = "" }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!gateOpen || prompt.checking || prompt.failure != nil
                          || (isCreation && (!creating || !hasCreationTarget || operation != creationOperation)))
                .accessibilityIdentifier(isCreation ? "session-create-confirm" : "session-operation-confirm")
            }
        }
        .font(.caption)
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.10))
    }

    @ViewBuilder private func operationResult(_ target: SessionOperation.Target) -> some View {
        if let result = store.operationResults[target] {
            VStack(alignment: .leading, spacing: 4) {
                switch result {
                case .persistentOpened(let session):
                    creationReceipt(L("已创建持久终端 · \(session.host)"), session.id, .persistent(id: session.id))
                case .residentOpened(let session):
                    creationReceipt(L("已创建常驻 Shell · \(session.label) · 预热 \(session.warmupMs) 毫秒"),
                                    session.id, .resident(id: session.id))
                case .inputAccepted:
                    Text(L("输入已送入终端。可手动读取本次累积的输出。"))
                case .executed(let result):
                    Text(result.exitCode.map { L("退出码 \($0) · \(result.durationMs) 毫秒") }
                         ?? L("未返回退出码。"))
                        .foregroundStyle(result.exitedZero ? Color.primary : Color.orange)
                    if result.isTruncated {
                        Text(L("输出已截断，中间丢弃约 \(result.droppedBytes) 字节。"))
                            .foregroundStyle(.orange)
                    }
                    if !result.stdout.isEmpty || !result.stderr.isEmpty {
                        output(result.stdout + result.stderr, id: "resident-command-output", maxHeight: 90)
                    }
                case .failure(let failure):
                    Text(failure == .routeMissing ? L("当前服务不支持此会话操作。") : failure.text)
                        .foregroundStyle(.orange).textSelection(.enabled)
                    if store.uncertainOperations.contains(target) {
                        Button(L("我已核对，允许重新确认")) { store.acknowledgeUnknown(target) }
                            .accessibilityIdentifier("session-acknowledge-unknown")
                    }
                }
            }
            .font(.caption)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("session-operation-result")
        } else if store.unsupportedRoutes.contains(target.route) {
            Text(L("当前服务不支持此会话操作。"))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("session-operation-result")
        }
    }

    private func creationReceipt(_ title: String, _ id: String, _ target: SessionNavigation) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(id).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
            }
            Spacer()
            Button(L("定位会话")) { locate(target) }
                .accessibilityIdentifier("session-locate-created")
        }
    }

    private func output(_ text: String, id: String, maxHeight: CGFloat) -> some View {
        ScrollView {
            Text(text)
                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: maxHeight)
        .accessibilityIdentifier(id)
    }
}
