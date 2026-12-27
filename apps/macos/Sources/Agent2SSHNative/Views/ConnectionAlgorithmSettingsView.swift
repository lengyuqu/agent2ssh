import SwiftUI

/// Settings → 连接: SSH algorithm preferences (PM22 A).
///
/// The values come from `GET /algo/prefs` and show the built-in defaults next
/// to any field that differs from them. Saving sends all eight lists whole and
/// re-reads what the daemon stored; it only affects handshakes started after
/// the save — existing sessions are never touched.
struct ConnectionAlgorithmSettingsView: View {
    @Bindable var workspace: Workspace
    private var store: RulesStore { workspace.rules }

    private struct Field {
        let keyPath: WritableKeyPath<SshAlgoPrefs, String>
        let defaultKeyPath: KeyPath<SshAlgoPrefs, String>
        let title: String
        let identifier: String
    }

    private let fields: [Field] = [
        .init(keyPath: \.kex, defaultKeyPath: \.kex, title: L("密钥交换（KEX）"), identifier: "kex"),
        .init(keyPath: \.hostkey, defaultKeyPath: \.hostkey, title: L("主机密钥"), identifier: "hostkey"),
        .init(keyPath: \.cipherCs, defaultKeyPath: \.cipherCs, title: L("客户端→服务端加密"), identifier: "cipher-cs"),
        .init(keyPath: \.cipherSc, defaultKeyPath: \.cipherSc, title: L("服务端→客户端加密"), identifier: "cipher-sc"),
        .init(keyPath: \.macCs, defaultKeyPath: \.macCs, title: L("客户端→服务端 MAC"), identifier: "mac-cs"),
        .init(keyPath: \.macSc, defaultKeyPath: \.macSc, title: L("服务端→客户端 MAC"), identifier: "mac-sc"),
        .init(keyPath: \.compCs, defaultKeyPath: \.compCs, title: L("客户端→服务端压缩"), identifier: "comp-cs"),
        .init(keyPath: \.compSc, defaultKeyPath: \.compSc, title: L("服务端→客户端压缩"), identifier: "comp-sc"),
    ]

    var body: some View {
        Group {
            switch store.algoStatus {
            case .unknown:
                ProgressView(L("正在读取 SSH 算法偏好…"))
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("algo-loading")
            case .unsupported:
                unavailable(store.algoStatus.message(subject: L("SSH 算法偏好")) ?? L("当前 daemon 不支持 SSH 算法偏好。"),
                            identifier: "algo-unsupported")
            case .unauthorized:
                unavailable(store.algoStatus.message(subject: L("SSH 算法偏好")) ?? L("当前令牌无权使用 SSH 算法偏好。"),
                            identifier: "algo-unauthorized")
            case .offline, .failed:
                VStack(spacing: 8) {
                    unavailable(store.algoError ?? L("无法读取 SSH 算法偏好。"), identifier: "algo-failed")
                    Button(L("重试")) { Task { await store.loadAlgo(force: true) } }
                        .accessibilityIdentifier("algo-retry")
                }
            case .ready:
                ready
            }
        }
.background(.background)
        .task(id: workspace.instanceToken) {
            await store.loadAlgo()
        }
        .confirmationDialog(
            store.pendingConfirmation?.title ?? L("确认操作？"),
            isPresented: Binding(
                get: { store.pendingConfirmation?.action == .resetAlgo },
                set: { if !$0 { store.cancelConfirmation() } }),
            presenting: store.pendingConfirmation
        ) { plan in
            Button(plan.confirmTitle) { Task { await store.confirmPending() } }
                .accessibilityIdentifier("algo-confirm-reset")
            Button(L("取消"), role: .cancel) { store.cancelConfirmation() }
                .accessibilityIdentifier("algo-cancel-reset")
        } message: { plan in
            Text(workspace.settingsConfirmation(plan.message))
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
                Text(L("算法偏好仅影响之后建立的 SSH 连接；保存不会断开、中断或重新协商现有 SSH 会话。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let state = store.algoState {
                    summary(state)
                }
                HStack(spacing: 6) {
                    if let message = store.algoError {
                        Text(message).font(.caption).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("algo-error")
                    }
                }
                if let notice = store.algoNotice {
                    Text(notice).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("algo-notice")
                }
                if store.algoLoading { ProgressView().controlSize(.small) }
                ForEach(fields, id: \.identifier) { field in
                    fieldRow(field)
                }
                HStack(spacing: 8) {
                    Button(L("保存算法偏好")) { Task { await store.saveAlgo() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.busy != nil || !store.algoDirty)
                        .accessibilityIdentifier("algo-save")
                    Button(L("恢复默认…")) { store.beginResetAlgo() }
                        .disabled(store.busy != nil || (store.algoState?.custom != true && !store.algoDirty))
                        .accessibilityIdentifier("algo-reset")
                    Button {
                        Task { await store.loadAlgo(force: true) }
                    } label: {
                        Label(L("刷新"), systemImage: "arrow.clockwise")
                    }
                    .disabled(store.busy != nil || store.algoLoading)
                    .accessibilityIdentifier("algo-refresh")
                    if store.algoDirty {
                        Text(L("有未保存的修改")).font(.caption).foregroundStyle(.orange)
                            .accessibilityIdentifier("algo-dirty")
                    }
                }
            }
            .padding(14)
        }
    }

    private func summary(_ state: AlgoPrefsState) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: state.custom ? "slider.horizontal.3" : "checkmark.shield")
                    .foregroundStyle(state.custom ? Color.orange : Color.secondary)
                Text(state.custom ? L("当前使用自定义算法列表") : L("当前使用内置默认算法"))
                    .font(.callout.weight(.medium))
                    .accessibilityIdentifier("algo-custom-state")
                Spacer()
            }
            if state.differences.isEmpty {
                Text(L("当前算法与内置默认值完全一致。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("algo-no-differences")
            } else {
                Text(L("与内置默认值的差异（\(state.differences.count) 项）："))
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(state.differences, id: \.field) { diff in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(diff.title).font(.caption.weight(.medium))
                        Text(L("当前：\(diff.current)")).font(.caption2).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(L("默认：\(diff.defaultValue)")).font(.caption2).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("algo-diff-\(diff.field)")
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
    }

    private func fieldRow(_ field: Field) -> some View {
        let defaults = store.algoState?.defaults
        let draft = store.algoDraft ?? store.algoState?.prefs
        let value = draft?[keyPath: field.keyPath] ?? ""
        let defaultValue = defaults?[keyPath: field.defaultKeyPath] ?? ""
        let differsFromDefault = !value.isEmpty && value != defaultValue
        return VStack(alignment: .leading, spacing: 2) {
            Text(field.title).font(.caption.weight(.medium))
            TextField(L("逗号分隔的算法名，按优先顺序排列"), text: Binding(
                get: { value },
                set: { next in
                    var updated = draft ?? SshAlgoPrefs(kex: "", hostkey: "", cipherCs: "",
                                                        cipherSc: "", macCs: "", macSc: "",
                                                        compCs: "", compSc: "")
                    updated[keyPath: field.keyPath] = next
                    store.setAlgoDraft(updated)
                }))
                .textFieldStyle(.roundedBorder)
                .font(.system(.caption, design: .monospaced))
                .disabled(store.busy != nil)
                .accessibilityIdentifier("algo-field-\(field.identifier)")
            if differsFromDefault {
                Text(L("默认：\(defaultValue)"))
                    .font(.caption2).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
