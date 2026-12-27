import SwiftUI

struct IndependentFilePermissionsView: View {
    let pane: IndependentFilePaneModel
    let id: String

    private var model: IndependentFilePermissions { pane.permissions }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let mode = model.previewMode {
                preview(mode)
            } else if model.advanced.panel != nil {
                AdvancedSftpPanel(model: model.advanced, search: {}, changeMode: { model.preview(in: pane) },
                    locate: { _ in }, changeTitle: L("预览权限变更"), dismiss: model.close)
            } else {
                HStack {
                    Text(L("远端权限")).font(.headline)
                    Spacer()
                    Button(L("关闭"), action: model.close)
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("file-advanced-close")
                }
                if model.connecting { ProgressView().controlSize(.small) }
                if let error = model.error {
                    Text(error).foregroundStyle(.orange).textSelection(.enabled)
                        .accessibilityIdentifier("file-advanced-status")
                }
            }
            if let receipt = model.receipt {
                Text(receipt).font(.caption).textSelection(.enabled)
                    .accessibilityIdentifier(id + "-permissions-receipt")
            }
        }
        .padding(14)
        .frame(width: 525)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id + "-permissions-sheet")
    }

    private func preview(_ mode: UInt32) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("预览权限变更")).font(.headline)
            Text(pane.address).font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(model.advanced.stats) { item in
                        if let old = item.metadata.mode {
                            HStack {
                                Text(item.metadata.path).textSelection(.enabled)
                                Spacer()
                                Text(AdvancedSftpController.modeText(old) + " → " + AdvancedSftpController.modeText(mode))
                            }
                            .font(.caption.monospaced())
                        }
                    }
                }
            }
            .frame(maxHeight: 140)
            HStack {
                Spacer()
                Button(L("取消"), action: model.cancelPreview)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier(id + "-permissions-cancel")
                Button(L("确认修改权限")) { model.commit(in: pane) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canCommit)
                    .accessibilityIdentifier(id + "-permissions-confirm")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id + "-permissions-preview")
    }
}
