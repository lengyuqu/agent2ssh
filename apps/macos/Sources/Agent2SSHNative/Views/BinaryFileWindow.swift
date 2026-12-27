import AppKit
import SwiftUI

@MainActor
final class BinaryFileWindowCoordinator {
    private var controller: NSWindowController?
    private var model: BinaryFileModel?
    private weak var workspace: Workspace?

    func openFromPalette(_ entry: BinaryFileEntry = .read, host: String, path: String?, workspace: Workspace) {
        if let model, self.workspace === workspace,
           controller?.window != nil {
            let sameTarget = model.entry == entry && model.host == host
                && (path == nil || model.path.utf8.elementsEqual((path ?? "").utf8))
            let hasDraft = model.busy || model.uncertain != nil || model.preview != nil
                || !model.input.isEmpty || !model.path.isEmpty
            let isComposing = NativeKeyboardInput.hasMarkedText(controller?.window?.firstResponder)
            guard !isComposing, sameTarget || !hasDraft else {
                workspace.noteAction(L("请先处理当前文件草稿，再使用命令面板导航。"))
                return
            }
            if sameTarget {
                controller?.window?.makeKeyAndOrderFront(nil)
                return
            }
            model.path = path ?? ""
        }
        open(entry, host: host, path: path, workspace: workspace)
    }

    func open(_ entry: BinaryFileEntry, host: String?, path: String?, workspace: Workspace) {
        if let controller, let model, self.workspace === workspace,
           controller.window?.isVisible == true || model.busy || model.uncertain != nil {
            if !model.busy, model.uncertain == nil, model.preview == nil, model.input.isEmpty {
                model.entry = entry
                if let host { model.host = host }
                if let path { model.path = path }
            }
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
            return
        }
        let model = BinaryFileModel(entry: entry, host: host ?? "",
                                    transport: WorkspaceBinaryFileTransport(workspace: workspace))
        if let path { model.path = path }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 770, height: 670),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = workspace.remoteServiceName.map { L("Base64 文件 · \($0)") } ?? L("Base64 文件")
        window.identifier = NSUserInterfaceItemIdentifier("binary-file-window")
        window.setAccessibilityIdentifier("binary-file-window")
        window.contentMinSize = NSSize(width: 640, height: 480)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BinaryFileWindow(workspace: workspace, model: model).nativeAppTheme())
        window.center()
        let controller = NSWindowController(window: window)
        self.controller = controller
        self.model = model
        self.workspace = workspace
        controller.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }
}

struct BinaryFileWindow: View {
    let workspace: Workspace
    @Bindable var model: BinaryFileModel

    private var availability: PaletteAvailability { McpPaletteCondition.binaryFiles.availability(in: workspace) }
    private var editLocked: Bool { model.busy || model.uncertain != nil || model.preview != nil }
    private var hasTarget: Bool {
        availability.isEnabled && workspace.hosts.contains { $0.name == model.host } && !model.path.isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                Text(L("Base64 文件")).font(.title2.weight(.semibold))
                if let service = workspace.remoteServiceName {
                    Text(L("远程服务 · \(service)")).foregroundStyle(.secondary)
                        .accessibilityIdentifier("binary-file-service")
                }
                Text(L("浏览 SSH 文件的字节、行与日志。读写完整文件的上限为 5 MiB。"))
                    .font(.subheadline).foregroundStyle(.secondary)
                targetFields
                if let reason = availability.reason {
                    Label(reason, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("binary-file-unavailable")
                }
                if model.entry == .read {
                    BinaryFileReadControls(model: model, hasTarget: hasTarget)
                        .disabled(editLocked)
                }
                if model.entry == .write {
                    Divider()
                    writeFields
                }
                if let review = model.preview { reviewFields(review) }
                if let review = model.uncertain { unknownFields(review) }
                if model.hasCurrentSnapshot, let snapshot = model.snapshot {
                    Divider()
                    outputFields(snapshot)
                }
                if let message = model.message {
                    Label(message, systemImage: model.hasError ? "exclamationmark.circle" : "checkmark.circle")
                        .foregroundStyle(model.hasError ? Color.orange : Color.secondary)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("binary-file-status")
                }
                if model.busy { ProgressView().controlSize(.small) }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var targetFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(L("操作"), selection: $model.entry) {
                Text(L("读取")).tag(BinaryFileEntry.read)
                Text(L("写入")).tag(BinaryFileEntry.write)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("binary-file-entry")
            Picker(L("SSH 主机"), selection: $model.host) {
                Text(L("请选择主机")).tag("")
                if !model.host.isEmpty, !workspace.hosts.contains(where: { $0.name == model.host }) {
                    Text(model.host).tag(model.host)
                }
                ForEach(workspace.hosts, id: \.name) { host in
                    Text(host.name).tag(host.name)
                }
            }
            .accessibilityIdentifier("binary-file-host")
            TextField(L("远端绝对路径"), text: $model.path, prompt: Text("/tmp/example.bin"))
                .accessibilityIdentifier("binary-file-path")
            Button(L("读取完整文件")) { Task { await model.read() } }
                .disabled(!hasTarget)
                .accessibilityIdentifier("binary-file-read")
        }
        .disabled(editLocked)
    }

    private var writeFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(L("变更类型"), selection: $model.mode) {
                ForEach(BinaryFileWriteMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .accessibilityIdentifier("binary-file-write-mode")
            if model.mode != .create {
                Text(L("替换或追加需先读取同一路径的完整文件。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(L("Base64 输入")).font(.headline)
            TextEditor(text: $model.input)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 90, idealHeight: 120)
                .border(.quaternary)
                .accessibilityLabel(L("Base64 输入"))
                .accessibilityIdentifier("binary-file-input")
            HStack {
                Button(L("从本地文件载入…")) { selectLocalFile() }
                    .accessibilityIdentifier("binary-file-load-local")
                Spacer()
                Button(L("预览写入…")) { model.prepare() }
                    .disabled(!hasTarget || model.input.isEmpty)
                    .accessibilityIdentifier("binary-file-preview")
            }
        }
        .disabled(editLocked)
    }

    private func reviewFields(_ review: BinaryFilePreview) -> some View {
        GroupBox(L("核对写入")) {
            VStack(alignment: .leading, spacing: 8) {
                evidence(review)
                if review.mode == .create {
                    Text(L("只在目标不存在时新建。")).foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    Button(L("取消")) { model.cancelPreview() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("binary-file-cancel")
                    Button(L("确认写入")) { Task { await model.confirm() } }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("binary-file-confirm")
                }
            }
            .padding(6)
        }
    }

    private func unknownFields(_ review: BinaryFilePreview) -> some View {
        GroupBox(L("写入结果待核对")) {
            VStack(alignment: .leading, spacing: 8) {
                evidence(review)
                Text(L("请只读核对原主机和路径。继续处理其他文件会清除当前草稿。"))
                    .foregroundStyle(.secondary)
                HStack {
                    Button(L("处理其他文件")) { model.leaveUncertainFile() }
                        .accessibilityIdentifier("binary-file-leave-uncertain")
                    Spacer()
                    Button(L("只读核对")) { Task { await model.checkWrite() } }
                        .accessibilityIdentifier("binary-file-check")
                }
                .disabled(model.busy)
            }
            .padding(6)
        }
    }

    private func evidence(_ review: BinaryFilePreview) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(L("变更类型"), value: review.mode.title)
            LabeledContent(L("SSH 主机"), value: review.operation.target.host)
            LabeledContent(L("远端绝对路径"), value: review.operation.target.path)
            if let prior = review.operation.prior {
                evidenceLine(L("原文件"), content: prior)
            }
            evidenceLine(L("输入字节"), content: review.input)
            evidenceLine(L("预期文件"), content: review.expected)
        }
        .textSelection(.enabled)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("binary-file-evidence")
    }

    private func evidenceLine(_ title: String, content: BinaryFileContent) -> some View {
        LabeledContent(title) {
            VStack(alignment: .trailing, spacing: 2) {
                Text(L("\(content.bytes.count) 字节"))
                Text("SHA-256  \(content.sha256)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func outputFields(_ snapshot: BinaryFileSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            evidenceLine(L("当前文件"), content: snapshot.content)
                .textSelection(.enabled)
            HStack {
                Text(L("Base64 输出")).font(.headline)
                Spacer()
                Button(L("复制 Base64")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(snapshot.content.base64, forType: .string)
                }
                .accessibilityIdentifier("binary-file-copy")
            }
            ScrollView {
                // A bounded visual preview keeps multi-megabyte reads responsive.
                // Copy Base64 uses the entire verified byte sequence.
                Text(snapshot.content.bytes.prefix(3072).base64EncodedString())
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
            }
            .frame(height: 82)
            .border(.quaternary)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("binary-file-output")
            if snapshot.content.bytes.count > 3072 {
                Text(L("预览显示前 4096 个字符，复制可获取完整 Base64。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func selectLocalFile() {
        guard let window = NSApp.keyWindow else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.beginSheetModal(for: window) { result in
            if result == .OK, let url = picker.url { model.loadLocalFile(url) }
        }
    }
}
