import AppKit
import SwiftUI

struct TransferQueueRows: View {
    let queue: TransferQueuePresentation
    let identifier: String
    var locatingIssue = false

    @State private var selection = TransferQueueSelection()
    @State private var copied = false

    private var taskID: UUID { queue.task.id }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Picker(L("筛选传输项"), selection: Binding(
                        get: { selection.filter(for: taskID) },
                        set: { selection.select($0, taskID: taskID) }
                    )) {
                        ForEach(TransferQueueSelection.Filter.allCases, id: \.self) { filter in
                            Text(filter.label).tag(filter)
                        }
                    }
                    .labelsHidden()
                    .accessibilityLabel(L("筛选传输项"))
                    .accessibilityIdentifier(identifier + "-filter")
                    .fixedSize()

                    Button(L("定位问题"), systemImage: "scope") {
                        if let id = selection.locateIssue(in: queue) {
                            proxy.scrollTo(id, anchor: .top)
                        }
                    }
                    .labelStyle(.iconOnly)
                    .help(L("定位问题"))
                    .disabled(queue.attentionCount == 0)
                    .accessibilityIdentifier(identifier + "-locate")

                    if copied {
                        Text(L("已复制")).foregroundStyle(.secondary)
                            .accessibilityIdentifier(identifier + "-copied")
                    }
                    Spacer(minLength: 0)
                }
                let visible = selection.rows(in: queue)
                if visible.isEmpty {
                    Text(!queue.hasRows ? L("暂无文件传输记录") : L("没有符合筛选条件的传输项"))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier(identifier + "-empty")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(visible) { row in
                                rowView(row)
                                    .id(row.id)
                            }
                        }
                    }
                    .defaultScrollAnchor(.top)
                    .accessibilityIdentifier(identifier + "-rows")
                }
            }
            .onAppear {
                if locatingIssue { selection.locateIssue(in: queue) }
            }
            .onChange(of: locatingIssue) { _, requested in
                if requested { selection.locateIssue(in: queue) }
            }
            .onChange(of: selection.location(for: taskID)) { _, id in
                if let id { proxy.scrollTo(id, anchor: .top) }
            }
        }
        .font(.caption)
    }

    private func rowView(_ row: TransferQueueRow) -> some View {
        let suffix = row.index.map(String.init) ?? "batch"
        let isLocated = selection.location(for: taskID) == row.id
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(row.title).fontWeight(isLocated ? .semibold : .regular)
                    .lineLimit(1).truncationMode(.middle).help(row.title)
                Spacer(minLength: 3)
                Text(row.stateLabel)
                    .foregroundStyle(row.needsAttention ? .orange : .secondary)
                copyMenu(row, suffix: suffix)
            }

            if let source = row.source {
                Text(L("来源：\(source)"))
                    .font(.system(.caption2, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle).help(source)
                    .textSelection(.enabled)
                    .accessibilityIdentifier(identifier + "-source-" + suffix)
            }
            Text(L("目标：\(row.destination)"))
                .font(.system(.caption2, design: .monospaced))
                .lineLimit(1).truncationMode(.middle).help(row.destination)
                .textSelection(.enabled)
                .accessibilityIdentifier(identifier + "-destination-" + suffix)

            if let progress = TransferQueueByteProgress(row.file) {
                ProgressView(value: progress.fraction) { Text(progress.label) }
                    .accessibilityIdentifier(identifier + "-progress-" + suffix)
            } else if row.state == .transferring || row.state == .resuming || row.state == .cancelling {
                ProgressView().controlSize(.mini)
                    .accessibilityIdentifier(identifier + "-progress-" + suffix)
            }
            if let offset = row.file?.resumedFrom, offset > 0 {
                Text(L("自 \(TransferQueueByteProgress.bytes(offset)) 继续")).foregroundStyle(.secondary)
            }
            if let reason = row.reason {
                Text(reason).foregroundStyle(.orange)
                    .lineLimit(2).help(reason).textSelection(.enabled)
            }
            if let next = row.nextStep {
                Text(next).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isLocated ? Color.accentColor.opacity(0.16) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 5))
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isLocated ? .isSelected : [])
        .accessibilityIdentifier(identifier + "-row-" + suffix)
    }

    private func copyMenu(_ row: TransferQueueRow, suffix: String) -> some View {
        Menu {
            if let source = row.source {
                Button(L("复制源路径")) { copy(source) }
                    .accessibilityIdentifier(identifier + "-copy-source-" + suffix)
            }
            Button(L("复制目标路径")) { copy(row.destination) }
                .accessibilityIdentifier(identifier + "-copy-destination-" + suffix)
            if let reason = row.reason {
                Button(L("复制失败原因")) { copy(reason) }
                    .accessibilityIdentifier(identifier + "-copy-reason-" + suffix)
            }
        } label: {
            Label(L("复制"), systemImage: "document.on.document").labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityIdentifier(identifier + "-copy-" + suffix)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(text, forType: .string)
    }
}

struct TransferQueueHeading: View {
    let queue: TransferQueuePresentation
    let stopping: Bool
    let identifier: String

    var body: some View {
        let task = queue.task
        VStack(alignment: .leading, spacing: 3) {
            Text(L("\(task.label) · \(task.endpointRoute)"))
                .lineLimit(1).truncationMode(.middle).help(task.endpointRoute)
            let state = stopping ? L("正在取消…") : task.stateLabel
            Text(L("\(state) · \(queue.completedLabel) · \(queue.attentionLabel)"))
                .font(.caption).monospacedDigit()
                .accessibilityIdentifier(identifier)
        }
    }
}

/// The preview can have multiple independently selected source folders.
struct TransferQueuePlanPaths: View {
    let plan: FileTransferPlan
    let host: String
    let identifier: String

    var body: some View {
        let local = L("此 Mac")
        let source = plan.direction == .local ? local : host
        let destination = plan.direction == .local ? host : local
        let roots = Set(plan.sourceRoots?.map(\.directory) ?? [plan.source])
        let sourcePath = roots.count > 1 ? L("\(roots.count) 个源目录") : roots.first ?? plan.source
        VStack(alignment: .leading, spacing: 2) {
            Text(L("\(plan.label) · \(source) → \(destination)"))
                .lineLimit(1).truncationMode(.middle)
            let paths = L("\(sourcePath) → \(plan.destination)")
            Text(paths).help(paths)
                .accessibilityIdentifier(identifier)
        }
        .font(.caption.monospaced())
        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
    }
}
