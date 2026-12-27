import AppKit
import SwiftUI

@MainActor
final class OrderedSFTPBatchWindowCoordinator {
    private var controller: NSWindowController?
    private var model: OrderedSFTPBatchModel?

    func openFromPalette(workspace: Workspace, host: String, operation: OrderedSFTPAction?, path: String?) {
        if model?.workspace !== workspace {
            open(workspace: workspace, host: host)
        }
        guard let model, model.workspace === workspace, let controller else { return }

        let first = model.drafts.first
        let empty = model.drafts.count == 1 && first?.action == .stat
            && first?.host.isEmpty == true && first?.path.isEmpty == true
            && first?.destination.isEmpty == true && first?.parameter.isEmpty == true
            && first?.content.isEmpty == true && model.receiptQuery.isEmpty && model.stopOnError
        let sameTarget = model.host == host && (operation == nil || (model.drafts.count == 1
            && first?.action == operation && first?.host.isEmpty == true
            && (path == nil || first?.path.utf8.elementsEqual((path ?? "").utf8) == true)))
        let isComposing = NativeKeyboardInput.hasMarkedText(controller.window?.firstResponder)
        guard !isComposing, sameTarget || (empty && model.batchID == nil && model.preview == nil && !model.busy) else {
            workspace.noteAction(L("请先处理当前文件草稿，再使用命令面板导航。"))
            return
        }
        if !sameTarget {
            model.host = host
            model.drafts = [OrderedSFTPDraft(action: operation ?? .stat, path: path ?? "")]
        }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    func open(workspace: Workspace, host: String?, checksumPath: String? = nil) {
        if let controller, let model, model.workspace === workspace {
            if let checksumPath, model.batchID == nil, model.preview == nil, !model.busy,
               model.drafts.count == 1, model.drafts[0].path.isEmpty {
                model.drafts[0].action = .checksum
                model.drafts[0].path = checksumPath
            }
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
            return
        }
        let model = OrderedSFTPBatchModel(workspace: workspace, host: host, checksumPath: checksumPath)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 830, height: 690),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = L("有序文件批处理")
        window.identifier = NSUserInterfaceItemIdentifier("sftp-ordered-batch-window")
        window.setAccessibilityIdentifier("sftp-ordered-batch-window")
        window.contentMinSize = NSSize(width: 680, height: 490)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: OrderedSFTPBatchWindow(model: model).nativeAppTheme())
        window.center()
        let controller = NSWindowController(window: window)
        self.controller = controller
        self.model = model
        controller.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }
}

struct OrderedSFTPBatchWindow: View {
    @Bindable var model: OrderedSFTPBatchModel
    @State private var clearReceipt = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(L("有序文件批处理")).font(.title2.bold())
                    Spacer()
                    Text(model.workspace.remoteServiceName ?? L("本地服务")).foregroundStyle(.secondary)
                    if model.busy { ProgressView().controlSize(.small) }
                }
                if let id = model.batchID {
                    receipt(id)
                } else if let plan = model.preview {
                    review(plan)
                } else {
                    editor
                    Divider()
                    lookup
                }
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).textSelection(.enabled)
                        .accessibilityIdentifier("sftp-ordered-batch-status")
                }
            }
            .padding(20)
        }
        .confirmationDialog(L("开始新批次？"), isPresented: $clearReceipt) {
            Button(L("清除本窗口回执并开始新批次"), role: .destructive) { model.newBatch() }
            Button(L("取消"), role: .cancel) {}
        } message: {
            Text(L("请先记录批次 ID。仍可按 ID 只读查询。"))
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !model.workspace.isPresentedService || !model.workspace.canUseIndependentFileTools {
                Text(L("请在当前远程服务的终端文件面板操作。"))
                    .font(.callout).foregroundStyle(.orange)
            } else if !model.workspace.supportsShared(OrderedSFTPBatchModel.boundRoute) {
                Text(L("当前服务不支持有序批次的路由核对。请更新 daemon 后重新连接。"))
                    .font(.callout).foregroundStyle(.orange)
            }
            HStack {
                if let selection = model.selection {
                    Text(selection.scope.route.host.name + " · " + selection.scope.route.host.address)
                        .accessibilityIdentifier("sftp-ordered-batch-host")
                } else {
                    hostPicker(L("默认 SSH 主机"), selection: $model.host, usesDefault: false)
                        .accessibilityIdentifier("sftp-ordered-batch-host")
                }
                Spacer()
                if model.supportsStop {
                    Toggle(L("遇到失败时停止"), isOn: $model.stopOnError)
                        .accessibilityIdentifier("sftp-ordered-batch-stop")
                } else {
                    Text(L("服务会在单项失败后继续。")).font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach($model.drafts) { draft in
                if let index = model.drafts.firstIndex(where: { $0.id == draft.wrappedValue.id }) {
                    draftRow(draft, index: index)
                }
            }
            HStack {
                Button(L("添加操作")) { model.drafts.append(.init()) }
                    .disabled(model.drafts.count >= OrderedSFTPRequest.itemLimit)
                    .accessibilityIdentifier("sftp-ordered-batch-add")
                Spacer()
                Button(L("预览批次…")) { model.prepare() }
                    .buttonStyle(.borderedProminent).disabled(!model.canStart)
                    .accessibilityIdentifier("sftp-ordered-batch-preview")
            }
        }
        .disabled(model.busy)
    }

    private func hostPicker(_ title: String, selection: Binding<String>, usesDefault: Bool) -> some View {
        Picker(title, selection: selection) {
            Text(usesDefault ? L("使用默认主机") : L("请选择主机")).tag("")
            if !selection.wrappedValue.isEmpty,
               !model.workspace.hosts.contains(where: { $0.name == selection.wrappedValue }) {
                Text(selection.wrappedValue).tag(selection.wrappedValue)
            }
            ForEach(model.workspace.hosts, id: \.name) { host in
                Text(host.name).tag(host.name)
            }
        }
    }

    private func draftRow(_ row: Binding<OrderedSFTPDraft>, index: Int) -> some View {
        let action = row.wrappedValue.action
        return GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L("第 \(index + 1) 项")).font(.caption.weight(.semibold))
                    Picker(L("操作"), selection: row.action) {
                        ForEach(OrderedSFTPAction.allCases) { action in
                            Text(action.title).tag(action)
                        }
                    }
                    .accessibilityIdentifier("sftp-ordered-batch-operation-\(index)")
                    if model.selection == nil {
                        hostPicker(L("主机"), selection: row.host, usesDefault: true)
                            .accessibilityIdentifier("sftp-ordered-batch-row-host-\(index)")
                    }
                    Spacer()
                    Button { model.move(index, by: -1) } label: {
                        Label(L("上移"), systemImage: "arrow.up").labelStyle(.iconOnly)
                    }.disabled(index == 0)
                        .accessibilityIdentifier("sftp-ordered-batch-up-\(index)")
                    Button { model.move(index, by: 1) } label: {
                        Label(L("下移"), systemImage: "arrow.down").labelStyle(.iconOnly)
                    }.disabled(index == model.drafts.count - 1)
                        .accessibilityIdentifier("sftp-ordered-batch-down-\(index)")
                    Button { model.drafts.remove(at: index) } label: {
                        Label(L("移除"), systemImage: "minus.circle").labelStyle(.iconOnly)
                    }
                    .accessibilityIdentifier("sftp-ordered-batch-remove-\(index)")
                }
                if action != .home {
                    TextField(L("远端绝对路径"), text: row.path).textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("sftp-ordered-batch-path-\(index)")
                }
                if action.requiresDestination {
                    TextField(L("目标绝对路径"), text: row.destination).textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("sftp-ordered-batch-destination-\(index)")
                }
                if action == .chmod || action == .search || action.requiresPriorDigest {
                    TextField(parameterLabel(action), text: row.parameter).textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("sftp-ordered-batch-parameter-\(index)")
                }
                if action.requiresContent {
                    TextEditor(text: row.content).font(.caption.monospaced()).frame(height: 54)
                        .border(.quaternary).accessibilityLabel(L("Base64 输入"))
                        .accessibilityIdentifier("sftp-ordered-batch-content-\(index)")
                }
            }
            .padding(4)
        }
    }

    private func parameterLabel(_ action: OrderedSFTPAction) -> String {
        switch action {
        case .chmod: L("新权限（八进制）")
        case .search: L("文件名通配符，如 *.txt")
        default: L("原文件完整内容的 SHA-256")
        }
    }

    private func review(_ plan: OrderedSFTPBatchPreview) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("核对批次")).font(.headline)
            Text(plan.stopOnError == true ? L("遇到失败时停止") : L("服务会在单项失败后继续。"))
            if plan.actions.contains(where: \.isMutation) {
                Text(L("更改按顺序生效。之前成功的操作会保留。"))
                    .font(.caption).foregroundStyle(.orange)
            }
            ForEach(Array(plan.items.enumerated()), id: \.element.id) { index, item in
                let action = plan.actions[index]
                GroupBox {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(L("第 \(index + 1) 项") + " · " + action.title + " · " +
                             (action.isMutation ? L("会更改文件或目录") : L("只读")))
                            .fontWeight(.semibold)
                        if let route = plan.routes[item.host] {
                            Text(route.profiles.map { $0.name + " · " + $0.address }.joined(separator: " → "))
                            if !route.proxies.isEmpty {
                                Text(route.proxies.map { $0.name + " · " + $0.host + ":\($0.port)" }.joined(separator: " → "))
                            }
                        }
                        if action != .home { Text(item.path) }
                        if let target = item.targetPath ?? item.newPath { Text("→ " + target) }
                        if let pattern = item.pattern { Text(pattern) }
                        if let mode = item.mode { Text(AdvancedSftpController.modeText(mode)) }
                        if let input = item.contentSha256 {
                            Text(L("\(item.contentSize) 字节") + " · SHA-256 " + input)
                        }
                        if let digest = item.expectedSha256 {
                            Text(L("原文件完整内容的 SHA-256") + "  " + digest)
                        }
                        if let maxBytes = item.maxBytes { Text(L("单页字节上限") + "  \(maxBytes)") }
                        if let limit = item.limit { Text(L("最多 \(limit) 条")) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4).font(.callout.monospaced()).textSelection(.enabled)
                }
                .accessibilityIdentifier("sftp-ordered-batch-review-\(index)")
            }
            if !model.isCurrent(plan) {
                Text(L("服务、主机路由或路径已变化，请重新预览。")).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button(L("返回编辑")) { model.clearPreview() }
                    .accessibilityIdentifier("sftp-ordered-batch-edit")
                Button(L("确认并执行批次")) { Task { await model.submit() } }
                    .buttonStyle(.borderedProminent).disabled(!model.canStart || !model.isCurrent(plan))
                    .accessibilityIdentifier("sftp-ordered-batch-confirm")
            }
        }
    }

    private var lookup: some View {
        HStack {
            TextField(L("批次 ID"), text: $model.receiptQuery).textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("sftp-ordered-batch-query-id")
            Button(L("查询批次")) { Task { await model.query() } }
                .disabled(!model.canQuery).accessibilityIdentifier("sftp-ordered-batch-query")
        }
    }

    private func receipt(_ id: UUID) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("批次 ID \(id.uuidString)")).font(.callout.monospaced()).textSelection(.enabled)
                .accessibilityIdentifier("sftp-ordered-batch-id")
            if let report = model.report {
                Text(L("已完成 \(report.completed)/\(report.total) 项 · 成功 \(report.successful) · 失败 \(report.failed) · 跳过 \(report.skipped ?? 0)"))
                    .accessibilityIdentifier("sftp-ordered-batch-summary")
                if !report.finished { Text(L("批次正在执行。")) }
                ForEach(report.results, id: \.index) { row in
                    resultRow(row)
                }
                if report.finished, report.completed < report.total, let submitted = model.submitted {
                    ForEach(report.completed..<report.total, id: \.self) { index in
                        let item = submitted.items[index]
                        let parts = [L("第 \(index + 1) 项"), submitted.actions[index].title,
                                     item.host, item.path, L("已跳过")]
                        Text(parts.joined(separator: " · "))
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("sftp-ordered-batch-result-\(index)")
                    }
                }
            } else {
                Text(model.busy ? L("等待结果。审批可在主窗口处理。") : L("批次结果待核对，请按原 ID 查询。"))
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(L("查询批次")) { Task { await model.query() } }
                    .disabled(!model.canQuery).accessibilityIdentifier("sftp-ordered-batch-query")
                Spacer()
                Button(L("新建批次…")) {
                    if model.report?.finished == true { model.newBatch() }
                    else { clearReceipt = true }
                }.disabled(model.busy)
            }
        }
    }

    private func resultRow(_ row: OrderedSFTPReport.Row) -> some View {
        let action = model.submitted?.actions[row.index]
        let status = row.ok ? (row.result?["verified"] == .bool(false) ? L("操作结果待核对") : L("操作成功"))
            : row.error?.text ?? "HTTP \(row.status)"
        let parts = [L("第 \(row.index + 1) 项"), action?.title ?? row.operation, row.host ?? "—", status]
        return GroupBox {
            VStack(alignment: .leading, spacing: 4) {
                Text(parts.joined(separator: " · "))
                    .fontWeight(.medium)
                    .foregroundStyle(row.ok ? Color.primary : Color.orange)
                if let item = model.submitted?.items[row.index] { Text(item.path) }
                if !row.ok, action?.isMutation == true {
                    Text(L("失败的更改请先核对远端状态。")).font(.caption).foregroundStyle(.secondary)
                }
                if let result = row.result {
                    DisclosureGroup(L("查看回执")) {
                        resultDetails(result)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
            .textSelection(.enabled)
        }
        .accessibilityIdentifier("sftp-ordered-batch-result-\(row.index)")
    }

    @ViewBuilder private func resultDetails(_ result: JSONValue) -> some View {
        if let base64 = result["content_base64"]?.stringValue,
           let bytes = Data(base64Encoded: base64),
           let digest = result["sha256"]?.stringValue,
           RemoteTextEncoding.sha256Hex(bytes) == digest.lowercased() {
            Text(L("\(bytes.count) 字节") + " · SHA-256 " + digest).font(.caption.monospaced())
            if result["truncated"] == .bool(true) {
                Text(L("此分段已达到读取上限。可调整范围或继续分页。")).font(.caption)
            }
            Text(BinaryFilePageText.safeText(Data(bytes.prefix(3072))) ??
                 bytes.prefix(3072).base64EncodedString()).font(.caption.monospaced())
            Button(L("复制本页 Base64")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(base64, forType: .string)
            }
        } else {
            let encoder = JSONEncoder()
            let _ = encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let encoded = (try? encoder.encode(result)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            Text(String(encoded.prefix(8192))).font(.caption.monospaced())
            if encoded.count > 8192 {
                Text(L("回执仅显示前 8192 个字符。")).font(.caption)
            }
        }
    }
}
