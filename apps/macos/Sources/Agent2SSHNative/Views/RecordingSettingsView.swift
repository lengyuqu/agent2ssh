import SwiftUI

/// Settings → 录制 (PM20).
///
/// The toggle is the daemon's opt-in `recording.json` setting and only affects
/// terminals opened afterwards. The list is the daemon's recordings directory;
/// replay never creates an SSH connection or a PTY.
struct RecordingSettingsView: View {
    let workspace: Workspace

    private var store: RecordingStore { workspace.recordings }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch store.state {
            case .unknown:
                ProgressView(L("正在读取终端录制设置…"))
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("recording-loading")
            case .unsupported:
                unavailable(store.state.message(subject: L("终端录制")) ?? L("当前 daemon 不支持终端录制。"),
                            identifier: "recording-unsupported")
            case .unauthorized:
                unavailable(store.state.message(subject: L("终端录制")) ?? L("当前令牌无权使用终端录制。"),
                            identifier: "recording-unauthorized")
            case .offline:
                VStack(spacing: 8) {
                    unavailable(L("daemon 未连接，暂时无法读取终端录制设置。"), identifier: "recording-offline")
                    Button(L("重试")) { Task { await store.refresh() } }
                        .accessibilityIdentifier("recording-retry")
                }
            case .failed(let detail):
                VStack(spacing: 8) {
                    unavailable(L("读取终端录制失败：\(detail)"), identifier: "recording-failed")
                    Button(L("重试")) { Task { await store.refresh() } }
                        .accessibilityIdentifier("recording-retry")
                }
            case .ready:
                ready
            }
        }
        .background(.background)
        .task(id: workspace.instanceToken) {
            await store.loadIfNeeded()
        }
        .confirmationDialog(
            L("永久删除终端录制？"),
            isPresented: Binding(
                get: { store.pendingDelete != nil },
                set: { if !$0 { store.cancelDelete() } }),
            presenting: store.pendingDelete
        ) { plan in
            Button(L("永久删除"), role: .destructive) {
                Task { await store.confirmDelete() }
            }
            .accessibilityIdentifier("recording-delete-confirm")
            Button(L("取消"), role: .cancel) { store.cancelDelete() }
                .accessibilityIdentifier("recording-delete-cancel")
        } message: { plan in
            let info = plan.recording
            Text(workspace.settingsConfirmation(L("将永久删除：「\(info.host)」（\(info.id)）\n创建：\(info.createdDisplay) · 时长：\(info.durationDisplay) · 大小：\(info.sizeDisplay) · 尺寸：\(info.dimensionDisplay)\n\n录制可能包含敏感终端输出，删除后无法恢复；不会删除其他录制。")))
        }
    }

    private func unavailable(_ text: String, identifier: String) -> some View {
        Label(text, systemImage: "info.circle")
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .accessibilityIdentifier(identifier)
    }

    private var ready: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                GroupBox {
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle(L("启用终端录制"), isOn: Binding(
                            get: { store.config?.enabled == true },
                            set: { value in Task { await store.setEnabled(value) } }))
                            .disabled(store.busy != nil || store.config == nil)
                            .accessibilityIdentifier("recording-enabled-toggle")
                        Text(L("开启后仅为之后新建的终端录制 asciicast v2 输出；已有终端、分屏、输入法与会话状态不受影响。录制内容可能包含敏感信息，不会进入 WebDAV 同步。"))
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if store.busy == .toggle {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text(L("正在保存录制开关…")).font(.caption).foregroundStyle(.secondary)
                            }
                            .accessibilityIdentifier("recording-toggle-busy")
                        }
                        if let error = store.configError {
                            Text(error).font(.caption).foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("recording-config-error")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                NoticeText(text: store.notice, error: false, identifier: "recording-notice")
                NoticeText(text: store.actionError, error: true, identifier: "recording-error")
                NoticeText(text: store.listError, error: true, identifier: "recording-list-error")

                HStack(spacing: 8) {
                    Text(L("录制列表")).font(.headline)
                    Text("\(store.filtered.count) / \(store.list.count)")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        Task { await store.refresh() }
                    } label: {
                        Label(L("刷新"), systemImage: "arrow.clockwise")
                    }
                    .disabled(store.listLoading || store.busy != nil)
                    .accessibilityIdentifier("recording-refresh")
                }
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(L("搜索主机或录制 ID"), text: Binding(
                        get: { store.searchText }, set: { store.searchText = $0 }))
                        .textFieldStyle(.plain)
                        .accessibilityIdentifier("recording-search")
                    if !store.searchText.isEmpty {
                        Button(L("清除搜索"), systemImage: "xmark.circle.fill") { store.searchText = "" }
                            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 8).frame(height: 28)
                .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))

                if store.listLoading && store.list.isEmpty {
                    ProgressView().controlSize(.small)
                        .accessibilityIdentifier("recording-list-loading")
                } else if store.listLoaded && store.list.isEmpty {
                    Text(L("还没有终端录制。开启录制并新建终端后，录制会列在这里。"))
                        .font(.callout).foregroundStyle(.secondary)
                        .padding(.vertical, 10)
                        .accessibilityIdentifier("recording-empty")
                } else if store.filtered.isEmpty && !store.list.isEmpty {
                    Text(L("没有匹配的录制。清除搜索可看到全部 \(store.list.count) 项。"))
                        .font(.callout).foregroundStyle(.secondary)
                        .padding(.vertical, 10)
                        .accessibilityIdentifier("recording-no-match")
                } else {
                    ForEach(store.filtered) { recording in
                        row(recording)
                    }
                }
                Text(L("回放在独立只读窗口中进行，不创建 SSH 连接或实际终端；删除前会再次确认。"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
        }
    }

    private func row(_ recording: RecordingInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(recording.host).font(.callout.weight(.medium))
                Text(recording.createdDisplay).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(L("回放")) { workspace.recordingPlayer.launch(recording) }
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("recording-play")
                Button(L("删除…"), role: .destructive) { store.beginDelete(recording) }
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("recording-delete")
            }
            Text(L("ID：\(recording.id)"))
                .font(.caption).foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(1).truncationMode(.middle)
            Text(L("时长 \(recording.durationDisplay) · 大小 \(recording.sizeDisplay) · 尺寸 \(recording.dimensionDisplay)"))
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recording-\(recording.id)")
    }
}

private struct NoticeText: View {
    let text: String?
    let error: Bool
    let identifier: String

    var body: some View {
        if let text, !text.isEmpty {
            Text(text)
                .font(.caption)
                .foregroundStyle(error ? Color.red : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityIdentifier(identifier)
        }
    }
}
