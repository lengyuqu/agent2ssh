import Foundation
import SwiftUI

struct DirectoryTransferReview {
    typealias Decision = DirectoryTransferPreview.Decision
    typealias Conflict = DirectoryTransferPreview.Conflict

    var conflictsOnly = false
    private(set) var choices: [Int: Decision] = [:]

    func decision(for conflict: Conflict) -> Decision { choices[conflict.id, default: .skip] }

    mutating func choose(_ decision: Decision, for conflict: Conflict) {
        guard conflict.options.contains(decision) else { return }
        choices[conflict.id] = decision
    }

    func counts(for conflicts: [Conflict]) -> [Decision: Int] {
        conflicts.reduce(into: [:]) { counts, conflict in
            counts[decision(for: conflict), default: 0] += 1
        }
    }

    struct Outcome {
        let stepCount: Int
        let skipped: Int
        let ordinary: [DirectoryTransferStep]
        let copies: [Int: String]
    }

    private struct ItemPath: Hashable {
        let source: Data
        let relative: Data

        init(source: String, relative: String) {
            self.source = Data(source.utf8)
            self.relative = Data(relative.utf8)
        }
    }

    func outcome(for preview: DirectoryTransferPreview, conflicts: [Conflict]) throws -> Outcome {
        let result = try preview.resolve(choices)
        let conflictsByPath = Dictionary(conflicts.map { conflict in
            (ItemPath(source: conflict.sourcePath ?? FilePath.join(preview.plan.source, conflict.path),
                      relative: conflict.path), conflict.id)
        }, uniquingKeysWith: { first, _ in first })
        var ordinary: [DirectoryTransferStep] = []
        var copies: [Int: String] = [:]
        for step in result.steps {
            if let id = conflictsByPath[ItemPath(source: step.source, relative: step.relativePath)] {
                if choices[id] == .keepBoth { copies[id] = step.destination }
            } else if !conflictsOnly {
                ordinary.append(step)
            }
        }
        return Outcome(stepCount: result.steps.count, skipped: result.skipped, ordinary: ordinary, copies: copies)
    }
}

struct DirectoryTransferPreviewView: View {
    let preview: DirectoryTransferPreview
    let confirm: ([Int: DirectoryTransferPreview.Decision]) -> Void
    let cancel: () -> Void
    var connection: String? = nil
    @State private var review = DirectoryTransferReview()
    @State private var reviewingOverwrite = false

    var body: some View {
        let conflicts = preview.conflicts
        let counts = review.counts(for: conflicts)
        let resolved = Result { try review.outcome(for: preview, conflicts: conflicts) }
        let outcome = try? resolved.get()
        VStack(alignment: .leading, spacing: 10) {
            if let connection, let file = preview.singleFile, let step = outcome?.ordinary.first {
                Text(preview.plan.label + " · " + file.name).font(.headline).textSelection(.enabled)
                HStack {
                    Text(connection).accessibilityIdentifier("file-directory-route")
                    if let size = file.size { Text(TransferQueueByteProgress.bytes(size)) }
                }
                listedPath(L("来源"), path: step.source)
                listedPath(L("目标"), path: step.destination)
            } else {
                Text(L("目录传输预览")).font(.headline)
                Text(connection.map { $0 + " · " + preview.plan.label } ?? L("SSH 主机：\(preview.host) · \(preview.plan.label)"))
                    .textSelection(.enabled)
                    .accessibilityIdentifier("file-directory-route")
                listedPath(L("来源"), path: preview.plan.source, summary: true)
                listedPath(L("目标"), path: preview.plan.destination, summary: true)
                Text(L("共 \(preview.count) 项，\(conflicts.count) 项需要选择处理方式"))
                    .foregroundStyle(.secondary)
                if !conflicts.isEmpty {
                    Toggle(L("仅显示冲突"), isOn: $review.conflictsOnly)
                        .accessibilityIdentifier("file-directory-conflicts-only")
                    HStack {
                        bulk(.skip, conflicts: conflicts, id: "skip", title: L("全部跳过"))
                        bulk(.overwrite, conflicts: conflicts, id: "overwrite", title: L("覆盖可覆盖项"))
                        bulk(.keepBoth, conflicts: conflicts, id: "keep-both", title: L("为可复制项保留两份"))
                    }
                    Text(L("冲突决策：跳过 \(counts[.skip, default: 0]) · 覆盖 \(counts[.overwrite, default: 0]) · 保留两份 \(counts[.keepBoth, default: 0])"))
                        .font(.caption)
                        .accessibilityIdentifier("file-directory-decision-counts")
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(conflicts) { conflict in
                            conflictRow(conflict, copy: outcome?.copies[conflict.id])
                        }
                        ForEach(outcome?.ordinary ?? [], id: \.id) { step in
                            VStack(alignment: .leading, spacing: 2) {
                                listedPath(L("来源"), path: step.source)
                                listedPath(L("目标"), path: step.destination)
                            }
                            .accessibilityIdentifier("file-directory-item-" + step.relativePath)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, 8)
                }
                .frame(minHeight: 110, maxHeight: 310)
                if let outcome {
                    Text(L("按当前选择处理 \(outcome.stepCount) 项，跳过 \(outcome.skipped) 项。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("file-directory-impact")
                } else if case .failure(let error) = resolved {
                    Text(error.localizedDescription).foregroundStyle(.orange)
                        .accessibilityIdentifier("file-directory-resolution-error")
                }
                if reviewingOverwrite {
                    Text(L("将覆盖 \(counts[.overwrite, default: 0]) 个目标文件。写入前会重新核对目标。"))
                        .font(.caption)
                        .accessibilityIdentifier("file-directory-overwrite-review")
                }
            }
            actions(hasOverwrites: counts[.overwrite, default: 0] > 0, canStart: outcome != nil,
                    skipAll: outcome?.stepCount == 0 && (outcome?.skipped ?? 0) > 0)
        }
        .padding(20)
        .frame(width: 565)
        .onExitCommand(perform: cancel)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("file-directory-preview")
    }

    private func actions(hasOverwrites: Bool, canStart: Bool, skipAll: Bool) -> some View {
        HStack {
            Spacer()
            if reviewingOverwrite {
                Button(L("返回预览")) { reviewingOverwrite = false }
                    .accessibilityIdentifier("file-directory-back-to-preview")
            }
            Button(L("取消"), action: cancel)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("file-directory-cancel")
            if reviewingOverwrite {
                Button(L("确认覆盖并传输"), role: .destructive) { confirm(review.choices) }
                    .disabled(!canStart)
                    .accessibilityIdentifier("file-directory-confirm-overwrite")
            } else {
                Button(skipAll ? L("全部跳过并关闭") : L("开始传输")) {
                    if hasOverwrites { reviewingOverwrite = true }
                    else { confirm(review.choices) }
                }
                .disabled(!canStart)
                .accessibilityIdentifier("file-directory-confirm")
            }
        }
    }

    private func conflictRow(_ conflict: DirectoryTransferPreview.Conflict, copy: String?) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                listedPath(L("来源"), path: conflict.sourcePath ?? FilePath.join(preview.plan.source, conflict.path))
                if let existing = conflict.destinationPath {
                    listedPath(L("目标"), path: existing)
                }
                if let anotherSource = conflict.duplicateSource {
                    listedPath(L("另一来源"), path: anotherSource)
                }
                Text(detail(conflict)).font(.caption).foregroundStyle(.secondary)
                if let (source, target) = preview.versions(for: conflict) {
                    Text(L("来源") + " · " + metadata(source) + "\n" + L("目标") + " · " + metadata(target))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let copy {
                    listedPath(L("副本"), path: copy)
                        .accessibilityIdentifier("file-directory-copy-path-" + conflict.path)
                }
            }
            Spacer(minLength: 4)
            let id = "file-directory-conflict-" + conflict.path
            if conflict.options.count > 1 {
                Picker(L("处理 \(conflict.path)"), selection: Binding(
                    get: { review.decision(for: conflict) },
                    set: { review.choose($0, for: conflict) })) {
                    ForEach(conflict.options, id: \.self) { decision in
                        Text(decision.title).tag(decision)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(reviewingOverwrite)
                .accessibilityLabel(L("处理 \(conflict.path)"))
                .accessibilityIdentifier(id)
            } else {
                Text(L("跳过"))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(id)
            }
        }
    }

    private func metadata(_ entry: FileEntry) -> String {
        [entry.size.map { TransferQueueByteProgress.bytes($0) },
         entry.modifiedUnix.map { Date(timeIntervalSince1970: $0).formatted() }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private func listedPath(_ title: String, path: String, summary: Bool = false) -> some View {
        Text(L("\(title)：\(path)"))
            .font(.caption.monospaced())
            .lineLimit(summary ? 1 : nil)
            .truncationMode(.middle)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .help(path)
    }

    private func bulk(_ decision: DirectoryTransferPreview.Decision, conflicts: [DirectoryTransferPreview.Conflict],
                      id: String, title: String) -> some View {
        Button(title) {
            for conflict in conflicts { review.choose(decision, for: conflict) }
        }
        .disabled(reviewingOverwrite || !conflicts.contains { $0.options.contains(decision) })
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
