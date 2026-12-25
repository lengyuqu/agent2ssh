import AppKit
import SwiftUI

/// The read-only preview. A light overlay inside the file panel rather than a
/// resident pane or a separate window: it opens and closes instantly, keeps the
/// list (and therefore its selection and scroll offset) alive underneath, and
/// disappears without leaving anything behind. There is deliberately no edit
/// surface, no save action and no way to execute the content.
struct FilePreviewView: View {
    let request: FilePreviewRequest
    let content: FilePreviewContent?
    let loading: Bool
    let detail: String?
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            body(detail: detail)
        }
        .background(.background)
        .overlay(alignment: .topTrailing) { closeButton.padding(6) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("file-preview")
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(request.isLocal ? Color.secondary : Color.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(request.name)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1).truncationMode(.middle)
                        .accessibilityIdentifier("file-preview-name")
                    Text(request.side.title)
                        .font(.caption2)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(request.isLocal ? Color.secondary.opacity(0.16)
                                                    : Color.accentColor.opacity(0.18),
                                    in: RoundedRectangle(cornerRadius: 4))
                        .accessibilityIdentifier("file-preview-side")
                    Text(L("只读"))
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityIdentifier("file-preview-readonly")
                    Text(languageName)
                        .font(.caption2)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(.secondary)
                        .help(L("语法着色仅影响显示，不改变原文或复制内容。"))
                        .accessibilityIdentifier("file-preview-language")
                }
                Text(request.path)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .help(request.path)
                    .accessibilityIdentifier("file-preview-path")
            }
            Spacer(minLength: 8)
            metadata
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private var languageName: String {
        PreviewLanguage.detect(fileName: request.name).displayName
    }

    private var closeButton: some View {
        Button(L("关闭预览"), systemImage: "xmark", action: close)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .keyboardShortcut(.cancelAction)
            .help(L("关闭预览  Esc"))
            .accessibilityIdentifier("file-preview-close")
    }

    private var metadata: some View {
        HStack(spacing: 10) {
            if let size = sizeText {
                Text(size).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityIdentifier("file-preview-size")
            }
            if let modified = request.listedModified {
                Text(Date(timeIntervalSince1970: modified).formatted(date: .numeric, time: .shortened))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityIdentifier("file-preview-modified")
            }
        }
    }

    private var sizeText: String? {
        if case .truncated(let size) = content, let size { return Self.bytes(size) }
        return request.listedSize.map(Self.bytes)
    }

    @ViewBuilder private func body(detail: String?) -> some View {
        if loading {
            VStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(request.isLocal ? L("正在读取本机文件…") : L("正在通过当前 SSH 连接读取…"))
                    .font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("file-preview-loading")
        } else {
            switch content {
            case .text(let text):
                textBody(text)
            case .empty:
                notice(icon: "doc", title: L("空文件"),
                       detail: L("这个文件存在，大小为 0 字节。"),
                       identifier: "file-preview-empty")
            case .binary:
                notice(icon: "doc.badge.gearshape", title: L("二进制文件，不显示内容"),
                       detail: L("内容包含 NUL 字节或不是 UTF-8 文本。仅显示文件信息。"),
                       identifier: "file-preview-binary")
            case .nonUTF8:
                notice(icon: "textformat.abc.dottedunderline", title: L("不是 UTF-8 文本"),
                       detail: L("文件可以读取，但不是 UTF-8 编码。本客户端不做字符集猜测。"),
                       identifier: "file-preview-nonutf8")
            case .truncated(let size):
                notice(icon: "doc.badge.clock", title: L("文件超过预览上限"),
                       detail: L("大小 \(size.map(Self.bytes) ?? L("未知"))，超过 \(Self.bytes(FilePreviewPlanner.byteLimit)) 的预览上限。未传输文件内容。"),
                       identifier: "file-preview-truncated")
            case .unreadable(let failure):
                notice(icon: "exclamationmark.triangle", title: Self.title(failure),
                       detail: Self.explanation(failure, detail: detail),
                       identifier: "file-preview-unreadable")
            case nil:
                // No state and not loading: nothing was ever asked for. It must
                // not read as an empty file.
                notice(icon: "questionmark.circle", title: L("没有可显示的内容"),
                       detail: L("预览请求没有返回正文。"), identifier: "file-preview-unavailable")
            }
        }
    }

    /// Syntax coloring is display-only attributes over the exact source text:
    /// selection and Copy return the original characters byte-for-byte
    /// (including tabs, CRLF and a trailing newline), and long lines scroll
    /// horizontally. Tokenization runs off the main actor, keyed by request
    /// identity, so a closed or replaced preview can never paint stale colors.
    private func textBody(_ text: String) -> some View {
        PreviewTextPane(text: text, fileName: request.name, requestID: request.id, onEscape: close)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func notice(icon: String, title: String, detail: String, identifier: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.title2).foregroundStyle(.secondary)
            Text(title).font(.callout.weight(.semibold))
            Text(detail)
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier(identifier)
    }

    private var symbol: String {
        switch content {
        case .binary: "doc.badge.gearshape"
        case .truncated: "doc.badge.clock"
        case .unreadable: "exclamationmark.triangle"
        case .nonUTF8: "textformat.abc.dottedunderline"
        default: "doc.text"
        }
    }

    private static func title(_ failure: FilePreviewFailure) -> String {
        switch failure {
        case .noPermission: L("没有读取权限")
        case .missing: L("文件不存在")
        case .specialFile: L("不是普通文件")
        case .directory: L("这是一个目录")
        case .disconnected: L("终端已断开")
        case .capabilityMissing: L("当前服务不支持远端预览")
        case .busy: L("文件连接正忙")
        case .failed: L("无法预览")
        }
    }

    private static func explanation(_ failure: FilePreviewFailure, detail: String?) -> String {
        switch failure {
        case .noPermission: L("daemon 或本机拒绝读取这个文件。文件内容没有被发送。")
        case .missing: L("路径已不存在——可能已被删除、改名或移动。刷新目录后再试。")
        case .specialFile: L("符号链接、设备、套接字或管道不参与预览。")
        case .directory: L("双击目录会进入它，不会预览。")
        case .disconnected: L("预览使用的是原终端的 SSH 连接。连接结束后需要重新打开终端。")
        case .capabilityMissing: L("这个 daemon 没有声明 sftp.terminal.read。远端预览已关闭，本机文件仍可预览。")
        case .busy: L("当前窗格的文件连接正在进行传输。等它完成后再预览，避免另开连接。")
        case .failed: detail ?? L("读取失败。")
        }
    }

    static func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
    }
}

/// Remembers which `NSTableView` backs which side of the panel.
///
/// SwiftUI does not expose "does this list have keyboard focus", and the guard
/// the space bar needs is exactly that: a bare space belongs to the terminal,
/// the path box, the filter field and the input method too. Registering the
/// real tables lets the monitor answer the question from the actual first
/// responder instead of guessing from state.
@MainActor
final class FileListFocusRegistry {
    private var tables: [FileSide: WeakBox] = [:]

    private struct WeakBox { weak var table: NSTableView? }

    func register(_ table: NSTableView?, side: FileSide) {
        guard let table else {
            tables[side] = nil
            return
        }
        tables[side] = WeakBox(table: table)
    }

    /// The side whose table contains `responder`, if any.
    func side(of responder: NSResponder?) -> FileSide? {
        guard let responder else { return nil }
        for (side, box) in tables {
            guard let table = box.table else { continue }
            if responder === table { return side }
            if let view = responder as? NSView, view.isDescendant(of: table) { return side }
        }
        return nil
    }

    var isEmpty: Bool { tables.values.allSatisfy { $0.table == nil } }
}

/// Reports the table that hosts one side's list. Placed in the list's own
/// background, so it can only ever register the table it sits inside.
struct FileListFocusProbe: NSViewRepresentable {
    let side: FileSide
    let registry: FileListFocusRegistry

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.side = side
        view.registry = registry
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.side = side
        nsView.registry = registry
        nsView.refresh()
    }

    static func dismantleNSView(_ nsView: ProbeView, coordinator: ()) {
        nsView.registry?.register(nil, side: nsView.side)
    }

    @MainActor
    final class ProbeView: NSView {
        var side: FileSide = .local
        var registry: FileListFocusRegistry?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            refresh()
        }

        override func layout() {
            super.layout()
            refresh()
        }

        func refresh() {
            guard let registry else { return }
            registry.register(hostTable(), side: side)
        }

        /// The nearest enclosing table. The probe is placed inside the list, so
        /// this is that list's table and never the other side's.
        private func hostTable() -> NSTableView? {
            var node: NSView? = superview
            while let current = node {
                if let table = current as? NSTableView { return table }
                node = current.superview
            }
            return nil
        }
    }
}

/// Installs a local key monitor for exactly the keys the file list owns, and
/// only while a file list actually holds keyboard focus.
///
/// A monitor rather than a SwiftUI `onKeyPress` because the guard has to be
/// about *the first responder*: the same space bar belongs to the terminal, the
/// path box, the filter field and the input method. Anything that is not a
/// registered file table is left untouched, so a bare space still reaches the
/// terminal and a composition still belongs to the IME.
struct FilePanelKeyMonitor: NSViewRepresentable {
    let registry: FileListFocusRegistry
    let preview: (FileSide) -> Void
    /// Closes the preview if one is open; returns whether it consumed the key.
    let closePreview: () -> Bool
    /// Reports which list (if any) owns the keyboard, for the panel's own
    /// state. Purely informational — the guard above does not depend on it.
    let onSideChange: (FileSide?) -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.registry = registry
        view.preview = preview
        view.closePreview = closePreview
        view.onSideChange = onSideChange
        return view
    }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        nsView.registry = registry
        nsView.preview = preview
        nsView.closePreview = closePreview
        nsView.onSideChange = onSideChange
    }

    static func dismantleNSView(_ nsView: MonitorView, coordinator: ()) {
        nsView.remove()
    }

    @MainActor
    final class MonitorView: NSView {
        var registry: FileListFocusRegistry?
        var onSideChange: ((FileSide?) -> Void)?
        var preview: ((FileSide) -> Void)?
        var closePreview: (() -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            remove()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                // A local monitor always runs on the main thread.
                let consumed = MainActor.assumeIsolated { self.handle(event) }
                return consumed ? nil : event
            }
        }

        func remove() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let window, window.isKeyWindow, window.attachedSheet == nil else { return false }
            let responder = window.firstResponder
            let side = registry?.side(of: responder)
            onSideChange?(side)
            guard let side else { return false }

            if event.keyCode == 53 {  // Escape
                return closePreview?() ?? false
            }
            // Space, with no modifiers and no autorepeat: a held space must not
            // fire a stream of previews.
            guard event.keyCode == 49,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
                  !event.isARepeat else { return false }
            preview?(side)
            return true
        }
    }
}
