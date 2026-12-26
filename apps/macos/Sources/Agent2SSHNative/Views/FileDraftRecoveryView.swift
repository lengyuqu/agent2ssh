import AppKit
import SwiftUI

struct FileDraftRecoveryBanner: View {
    let store: RemoteEditorStore

    var body: some View {
        if let recovery = store.recovery, !store.restorableRecords.isEmpty || recovery.unreadable > 0 || recovery.error != nil {
            HStack {
                Label(L("文件草稿恢复"), systemImage: "doc.badge.clock")
                    .font(.caption.weight(.semibold))
                Text(recovery.error ?? (recovery.unreadable > 0
                    ? L("有 \(recovery.unreadable) 份草稿副本无法读取，已保留。")
                    : L("有 \(store.restorableRecords.count) 份可恢复的文件草稿")))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L("查看草稿")) { store.openRecoveryList() }
                    .accessibilityIdentifier("editor-recovery-review")
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background(.quaternary)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("editor-recovery-banner")
        }
    }
}

struct FileDraftRecoveryPresentation: ViewModifier {
    let store: RemoteEditorStore

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(
            get: { store.recovery?.presented == true },
            set: { store.recovery?.presented = $0 }
        )) {
            FileDraftRecoveryView(store: store)
        }
    }
}

private struct FileDraftRecoveryView: View {
    let store: RemoteEditorStore
    @State private var pendingDiscard: FileDraftRecord?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("文件草稿恢复")).font(.headline)
            if let issue = error ?? store.recovery?.error {
                Text(issue).foregroundStyle(.orange)
                    .accessibilityIdentifier("editor-recovery-error")
            }
            if let count = store.recovery?.unreadable, count > 0 {
                Text(L("有 \(count) 份草稿副本无法读取，已保留。"))
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("editor-recovery-unreadable")
            }
            if store.restorableRecords.isEmpty {
                Text(L("当前没有可打开的文件草稿。")).foregroundStyle(.secondary)
            } else {
                List(store.restorableRecords) { record in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(record.name).fontWeight(.semibold)
                        Text([record.location, record.target.path, record.updatedAt.formatted()].joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        if record.attemptedSHA256 != nil {
                            Text(L("上次保存结果待确认")).font(.caption).foregroundStyle(.orange)
                        }
                        HStack {
                            Button(L("恢复草稿")) { store.restore(record) }
                                .accessibilityIdentifier("editor-recovery-open")
                            Button(L("复制草稿")) { Self.copy(record) }
                                .accessibilityIdentifier("editor-recovery-copy")
                            Button(L("放弃草稿"), role: .destructive) { pendingDiscard = record }
                                .accessibilityIdentifier("editor-recovery-discard")
                        }
                        .buttonStyle(.bordered).controlSize(.small)
                    }
                    .padding(.vertical, 3)
                }
                .accessibilityIdentifier("editor-recovery-list")
            }
            HStack {
                Button(L("刷新")) { error = nil; store.recovery?.reload() }
                    .accessibilityIdentifier("editor-recovery-retry")
                Spacer()
                Button(L("稍后")) { store.recovery?.presented = false }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("editor-recovery-later")
            }
        }
        .padding(16)
        .frame(width: 610, height: 345)
        .alert(L("永久放弃这份文件草稿？"), isPresented: Binding(
            get: { pendingDiscard != nil }, set: { if !$0 { pendingDiscard = nil } }
        ), presenting: pendingDiscard) { record in
            Button(L("放弃草稿"), role: .destructive) { error = store.recovery?.remove(record.id) }
                .accessibilityIdentifier("editor-recovery-confirm-discard")
            Button(L("取消"), role: .cancel) {}
        } message: { record in
            Text(record.location + " · " + record.target.path)
        }
    }

    static func copy(_ record: FileDraftRecord) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setData(record.bytes, forType: .string)
    }
}

struct FileDraftRecoveryEditorBar: View {
    let model: RemoteDraftModel
    let store: RemoteEditorStore

    var body: some View {
        if model.recoveryIssue != nil || model.recoveryNotice != nil {
            VStack(alignment: .leading, spacing: 5) {
                if let issue = model.recoveryIssue {
                    Text(issue).font(.caption).foregroundStyle(.orange)
                        .accessibilityIdentifier("editor-recovery-write-error")
                }
                if let notice = model.recoveryNotice {
                    Text(notice).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("editor-recovery-status")
                }
                if let record = model.restoredRecord {
                    HStack {
                        Button(L("只读核对原文件")) { Task { await store.verifyRestored(model) } }
                            .disabled(model.recoveryChecking)
                            .accessibilityIdentifier("editor-recovery-check")
                        Button(L("复制草稿")) { FileDraftRecoveryView.copy(record) }
                            .accessibilityIdentifier("editor-recovery-editor-copy")
                        Button(L("另存为新文件…")) { chooseDestination(record) }
                            .disabled(model.recoveryChecking)
                            .accessibilityIdentifier("editor-recovery-save-as")
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary)
        }
    }

    private func chooseDestination(_ record: FileDraftRecord) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = record.name + ".recovered"
        panel.prompt = L("另存为")
        guard let window = NSApp.keyWindow else { return }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in await model.saveRecoveredCopy(to: url) }
        }
    }
}
