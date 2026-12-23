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
    @State private var kind = SessionKind.persistent
    @State private var query = ""
    @State private var selected: String?
    @State private var closing: CloseTarget?
    @State private var writeLine = ""
    @State private var writeMessage: String?

    private var store: SessionStore { workspace.sessions }

    private enum SessionKind: Hashable { case persistent, resident, occupancy, connections }

    private struct CloseTarget: Identifiable {
        let id: String
        let name: String
        let host: String
        let resident: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if layout.shown(.activity) {
                Picker("", selection: $kind) {
                    Text(L("持久终端")).tag(SessionKind.persistent)
                    Text(L("常驻 Shell")).tag(SessionKind.resident)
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
            }
            switch kind {
            case .persistent: persistentSection
            case .resident: residentSection
            case .occupancy: SessionOccupancyView(workspace: workspace)
            case .connections: ConnectionDiagnosticsView(workspace: workspace)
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
        .onAppear {
            // Restoring the view or a window never reads; only it re-syncs the
            // authorization scope with the currently selected row.
            store.select(selected)
        }
        .onChange(of: selected, initial: true) { _, id in
            store.select(id)
            writeLine = ""
            writeMessage = nil
        }
        .onChange(of: kind) { _, newKind in
            // Switching segments clears write permission, an unconfirmed read
            // and any half-typed command; resident polling stops on leaving.
            store.closeDetail()
            store.clearSessionInteraction()
            selected = nil
            writeLine = ""
            writeMessage = nil
            if newKind == .persistent { store.select(selected) }
        }
        .onChange(of: workspace.hostRevision) { _, _ in
            if kind == .occupancy && !workspace.hasSharedCapability("sessions.usage") { kind = .persistent }
            if kind == .connections && !workspace.hasSharedCapability("connections.reconnect") { kind = .persistent }
            // A daemon instance change drops every object and authorization
            // that belonged to the previous one.
            store.closeDetail()
            store.clearSessionInteraction()
            selected = nil
            writeLine = ""
            writeMessage = nil
        }
        .onChange(of: workspace.eventStreamOnline) { _, online in
            // A dropped stream is a reconnect boundary: clear transient
            // authorizations and drafts instead of carrying them across.
            if !online {
                store.clearSessionInteraction()
                writeLine = ""
                writeMessage = nil
                if kind == .resident { store.closeDetail() }
            }
        }
        .onChange(of: workspace.available) { _, available in
            if !available {
                store.clearSessionInteraction()
                writeLine = ""
                writeMessage = nil
                store.closeDetail()
            }
        }
        .onChange(of: store.persistent) { _, rows in
            if let id = selected, !rows.contains(where: { $0.id == id }) {
                selected = nil
            }
        }
        .onDisappear {
            // Leaving the session surface: stop resident polling and drop
            // unconfirmed reads, write authorization and the draft.
            store.closeDetail()
            store.clearSessionInteraction()
            writeLine = ""
            writeMessage = nil
            closing = nil
        }
        .onExitCommand {
            // Escape also cancels the inline consuming-read confirmation.
            if store.readPrompt != nil { store.cancelReadPrompt() }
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
            RegionFoldButton(region: .activity, shown: layout.shown(.activity)) {
                layout.set(.activity, shown: !layout.shown(.activity))
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    // MARK: - Persistent PTY

    @ViewBuilder private var persistentSection: some View {
        if let failure = store.persistentError {
            failureState(failure, retry: { store.load() })
        } else if store.persistentLoaded && filteredPersistent.isEmpty {
            emptyState(store.persistent.isEmpty
                       ? L("当前没有持久终端会话。可用 CLI 或 MCP 打开后在这里查看。")
                       : L("没有匹配的会话。"))
        } else {
            List(selection: $selected) {
                ForEach(filteredPersistent) { session in
                    persistentRow(session).tag(session.id)
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            .accessibilityIdentifier("session-persistent-list")
            detailForSelected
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
                    .disabled(store.reading != nil || store.readPrompt != nil)
                    .help(L("取走这个会话当前累积的输出。其他客户端可能因此读不到这部分内容。"))
                    .accessibilityIdentifier("session-read-once")
                    Button(L("关闭会话…")) {
                        closing = CloseTarget(id: session.id, name: session.host,
                                              host: session.host, resident: false)
                    }
                    .buttonStyle(.borderless).font(.caption)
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
                        .accessibilityIdentifier("session-write-input")
                    if store.writing == session.id {
                        ProgressView().controlSize(.mini)
                    }
                    Button(L("提交")) { submitWrite(session) }
                        .buttonStyle(.borderless).font(.caption)
                        .disabled(writeLine.trimmingCharacters(in: .whitespaces).isEmpty
                                  || store.writing != nil)
                        .accessibilityIdentifier("session-write-submit")
                    Button(L("关闭写入")) {
                        store.disableWrite(); writeLine = ""; writeMessage = nil
                    }
                    .buttonStyle(.borderless).font(.caption)
                    .accessibilityIdentifier("session-write-off")
                }
                Text(L("将写入共享会话 \(shortID(session.id))（主机 \(session.host)）。其他客户端也会看到这段输入。客户端会按持久终端协议恰好追加一个行结束符。提交成功只代表输入已被接受，不代表远端命令执行成功。"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let message = writeMessage {
                    Text(message).font(.caption2).foregroundStyle(.orange)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("session-write-message")
                }
            }
        } else {
            Button(L("允许写入…")) {
                store.enableWrite(session.id); writeLine = ""; writeMessage = nil
            }
            .buttonStyle(.borderless).font(.caption)
            .help(L("允许后才可以向这个会话提交一行命令。默认关闭，并绑定当前会话与本地服务实例。"))
            .accessibilityIdentifier("session-write-enable")
        }
    }

    private func submitWrite(_ session: PersistentSession) {
        let line = writeLine
        let targetId = session.id
        writeMessage = nil
        Task {
            guard let outcome = await store.writeCurrent(line) else { return }
            // A late reply must not clear a newer session's input or overwrite
            // state after switching rows, segments, leaving or disabling write.
            guard outcome.sessionId == targetId,
                  store.selectedSessionId == targetId,
                  store.writeEnabled == targetId,
                  store.interactionEpoch == outcome.interactionEpoch else { return }
            switch outcome.failure {
            case nil:
                if writeLine == line {
                    writeLine = ""
                    writeMessage = L("输入已提交给本地服务（已按持久终端协议追加一个行结束符；不代表远端命令已执行）。")
                } else {
                    // A new draft typed while the request was in flight is
                    // kept intact rather than cleared by the late reply.
                    writeMessage = L("上一行已提交给本地服务（不代表远端命令已执行）；当前输入保留为新草稿。")
                }
            case .resultUnknown?:
                writeMessage = L("写入结果未知：请求可能已送达；不会自动重试。请核对会话输出或审计后再决定。")
            case let failure?:
                writeMessage = failure.text
            }
        }
    }

    // MARK: - Resident shells

    @ViewBuilder private var residentSection: some View {
        if let failure = store.residentError, store.resident.isEmpty {
            failureState(failure, retry: { store.load() })
        } else if store.residentLoaded && filteredResident.isEmpty {
            emptyState(store.resident.isEmpty
                       ? L("当前没有常驻 Shell。它由本地执行环境创建，本轮只观察与关闭。")
                       : L("没有匹配的会话。"))
        } else {
            List(selection: Binding(
                get: { store.residentDetail?.id },
                set: { id in
                    if let id, store.resident.contains(where: { $0.id == id }) {
                        store.openDetail(id)
                    } else {
                        store.closeDetail()
                    }
                })) {
                ForEach(filteredResident) { shell in
                    residentRow(shell).tag(shell.id)
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            .accessibilityIdentifier("session-resident-list")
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
                closing = CloseTarget(id: shell.id, name: shell.label.isEmpty ? shell.environment : shell.label,
                                      host: shell.environment, resident: true)
            } label: {
                Image(systemName: "xmark.circle").font(.caption2)
            }
            .buttonStyle(.borderless)
            .help(L("关闭这个常驻 Shell"))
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
                        closing = CloseTarget(id: detail.id,
                                              name: detail.label.isEmpty ? detail.environment : detail.label,
                                              host: detail.environment, resident: true)
                    }
                    .buttonStyle(.borderless).font(.caption)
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
        VStack(spacing: 6) {
            Image(systemName: "terminal").font(.title3).foregroundStyle(.tertiary)
            Text(text).font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .accessibilityIdentifier("session-empty")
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
                .disabled(store.closing != nil)
                .accessibilityIdentifier("session-close-confirm")
        }
        .padding(10)
        .background(.orange.opacity(0.10))
    }

    private func performClose(_ target: CloseTarget) {
        closing = nil
        Task {
            let outcome = target.resident
                ? await store.close(resident: target.id)
                : await store.close(persistent: target.id)
            switch outcome {
            case .success:
                if !target.resident {
                    selected = nil
                    writeLine = ""
                    writeMessage = nil
                }
                store.refreshAfterClose()
            case .failure(let failure):
                if !target.resident {
                    writeMessage = failure.text
                }
                // A lost reply is not retried; the list is re-read so the user
                // sees whether it is actually gone.
                store.refreshAfterClose()
            }
        }
    }

    private func shortID(_ id: String) -> String {
        String(id.prefix(8))
    }
}
