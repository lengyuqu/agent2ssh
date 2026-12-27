import SwiftUI

struct DirectoryTransferPreviewView: View {
    let preview: DirectoryTransferPreview
    let confirm: ([Int: DirectoryTransferPreview.Decision]) -> Void
    let cancel: () -> Void
    @State private var choices: [Int: DirectoryTransferPreview.Decision] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("目录传输预览")).font(.headline)
            Text("\(preview.plan.label) · \(preview.plan.destination)")
                .textSelection(.enabled)
            Text(L("共 \(preview.count) 项，\(preview.conflicts.count) 项需要选择处理方式"))
                .foregroundStyle(.secondary)
            if !preview.conflicts.isEmpty {
                HStack {
                    bulk(.skip, id: "skip", title: L("全部跳过"))
                    bulk(.overwrite, id: "overwrite", title: L("覆盖可覆盖项"))
                    bulk(.keepBoth, id: "keep-both", title: L("为可复制项保留两份"))
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(preview.conflicts) { conflict in
                            HStack(alignment: .center, spacing: 14) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(conflict.sourcePath ?? conflict.path).textSelection(.enabled)
                                    if let existing = conflict.duplicateSource {
                                        Text(existing).font(.caption.monospaced()).textSelection(.enabled)
                                    }
                                    Text(detail(conflict)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if conflict.options.count > 1 {
                                    Picker(L("处理 \(conflict.path)"), selection: Binding(
                                        get: { choices[conflict.id, default: .skip] },
                                        set: { choices[conflict.id] = $0 })) {
                                        ForEach(conflict.options, id: \.self) { decision in
                                            Text(decision.title).tag(decision)
                                        }
                                    }
                                    .labelsHidden()
                                    .fixedSize()
                                    .accessibilityLabel(L("处理 \(conflict.path)"))
                                    .accessibilityIdentifier("file-directory-conflict-" + conflict.path)
                                } else {
                                    Text(L("跳过"))
                                        .foregroundStyle(.secondary)
                                        .accessibilityIdentifier("file-directory-conflict-" + conflict.path)
                                }
                            }
                        }
                    }
                    .padding(.trailing, 8)
                }
                .frame(minHeight: 110, maxHeight: 355)
            }
            HStack {
                Spacer()
                Button(L("取消"), action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("file-directory-cancel")
                Button(L("开始传输")) { confirm(choices) }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("file-directory-confirm")
            }
        }
        .padding(20)
        .frame(width: 565)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("file-directory-preview")
    }

    private func bulk(_ decision: DirectoryTransferPreview.Decision, id: String, title: String) -> some View {
        Button(title) {
            for row in preview.conflicts where row.options.contains(decision) { choices[row.id] = decision }
        }
        .disabled(!preview.conflicts.contains { $0.options.contains(decision) })
        .accessibilityIdentifier("file-directory-bulk-" + id)
    }

    private func detail(_ conflict: DirectoryTransferPreview.Conflict) -> String {
        if conflict.duplicateSource != nil { return L("多个来源使用同一个目标文件名。") }
        if conflict.options.count == 1 { return L("源符号链接与特殊文件会跳过") }
        if let destination = conflict.destination {
            return L("源：\(kind(conflict.source)) · 目标：\(kind(destination))")
        }
        return kind(conflict.source)
    }

    private func kind(_ type: FileEntry.Kind) -> String {
        switch type {
        case .directory: L("目录")
        case .regular: L("文件")
        case .symlink: L("符号链接")
        case .other: L("其他")
        }
    }
}
