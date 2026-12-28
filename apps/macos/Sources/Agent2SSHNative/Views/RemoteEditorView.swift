import AppKit
import SwiftUI

/// Editable text overlay inside the terminal file panel. Double-click,
/// Space and Esc of the file list keep their read-only preview behavior; this
/// surface exists only when explicitly opened through "编辑".
struct RemoteEditorView: View {
    @Bindable var model: RemoteDraftModel
    let previewAllowed: Bool
    let onPreview: (() -> Void)?
    let onDownload: (() -> Void)?
    var recoveryStore: RemoteEditorStore? = nil

    private var isLocal: Bool { model.fileSide == .local }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if model.loading && !model.loaded {
                loadingBody
            } else if !model.loaded {
                unavailableBody
            } else if model.diffPresented {
                diffBody
            } else {
                if let recoveryStore { FileDraftRecoveryEditorBar(model: model, store: recoveryStore) }
                if model.restoredRecord == nil { banners }
                if model.closeConfirmationPending { closeConfirmBar }
                if model.reloadConfirmationPending { reloadConfirmBar }
                textBody
                footer
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-editor-view")
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "square.and.pencil").foregroundStyle(Color.accentColor)
                Text(model.name).font(.callout.weight(.semibold)).lineLimit(1)
                Text(model.locationLabel).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("editor-target-host")
                if model.isTextEditable {
                    Text(L("可编辑")).font(.caption2)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                        .accessibilityIdentifier("editor-editable-badge")
                }
                if model.loaded && model.isReadOnly {
                    Text(L("只读")).font(.caption2).foregroundStyle(.secondary)
                        .accessibilityIdentifier("editor-readonly-badge")
                }
                if model.isDirty {
                    Text(L("未保存"))
                        .font(.caption2).foregroundStyle(.orange)
                        .accessibilityIdentifier("editor-dirty-badge")
                }
                Text(model.statusLabel)
                    .font(.caption2).foregroundStyle(statusColor)
                    .accessibilityIdentifier("editor-status-label")
                Spacer(minLength: 8)
                if model.loaded && !model.diffPresented {
                    Button(L("在文件中查找"), systemImage: "magnifyingglass") {
                        (model.textView as? RemoteEditorTextView)?.onFind?()
                    }
                    .labelStyle(.iconOnly)
                    .help(L("在文件中查找  ⌘F"))
                    .accessibilityIdentifier("editor-find")
                }
                if model.loaded && model.restoredRecord == nil {
                    Button(L("撤销"), systemImage: "arrow.uturn.backward") { model.undo() }
                        .labelStyle(.iconOnly).disabled(!model.canUndo)
                        .accessibilityIdentifier("editor-undo")
                    Button(L("重做"), systemImage: "arrow.uturn.forward") { model.redo() }
                        .labelStyle(.iconOnly).disabled(!model.canRedo)
                        .accessibilityIdentifier("editor-redo")
                    Button(L("重载"), systemImage: "arrow.clockwise") { model.requestReload() }
                        .labelStyle(.iconOnly)
                        .disabled(model.isSaving || model.loading)
                        .help(isLocal ? L("重新读取本机文件（有未保存修改时先确认）")
                                      : L("重新读取远端文件（有未保存修改时先确认）"))
                        .accessibilityIdentifier("editor-reload")
                    if !model.diffPresented {
                        Button(L("差异"), systemImage: "arrow.left.arrow.right") { model.showDiff() }
                            .labelStyle(.iconOnly)
                            .disabled(model.isSaving)
                            .help(isLocal ? L("查看本机当前内容与草稿的差异")
                                          : L("只读读取远端当前内容，查看与草稿的差异"))
                            .accessibilityIdentifier("editor-diff")
                        Button(model.primaryActionTitle, systemImage: "square.and.arrow.down") {
                            model.performPrimaryAction()
                        }
                        .labelStyle(.iconOnly)
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(!model.primaryActionEnabled)
                        .help(saveHelp)
                        .accessibilityIdentifier("editor-save")
                    }
                }
                Button(L("关闭编辑器"), systemImage: "xmark") { model.handleEscape() }
                    .labelStyle(.iconOnly)
                    .keyboardShortcut(model.loaded && !model.diffPresented ? nil : .cancelAction)
                    .help(L("关闭编辑器（有草稿先确认）  Esc"))
                    .accessibilityIdentifier("editor-close")
            }
            .buttonStyle(.borderless)
            .font(.callout)
            Text(model.path)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                .help(model.path)
                .accessibilityIdentifier("editor-target-path")
            HStack(spacing: 8) {
                Text(L("来源窗格：\(model.originTitle)")).font(.caption2).foregroundStyle(.secondary)
                Text(model.lineEndingLabel).font(.caption2).foregroundStyle(.secondary)
                Text(model.encoding.hasBOM ? "UTF-8 BOM" : "UTF-8")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private var saveHelp: String {
        if isLocal {
            return model.savePhase == .unconfirmed ? L("只读核对本机文件  ⌘S")
                : L("保存到本机（带版本冲突检查）  ⌘S")
        }
        return model.savePhase == .unconfirmed ? L("只读核对远端文件（不会重发写入）  ⌘S")
            : L("保存到远端（带版本冲突检查）  ⌘S")
    }

    private var statusColor: Color {
        switch model.statusTone {
        case .error: return .red
        case .warning: return .orange
        case .info: return .accentColor
        case .neutral: return .secondary
        }
    }

    // MARK: Loading & non-editable states

    private var loadingBody: some View {
        VStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(isLocal ? L("正在读取本机文件…") : L("正在通过完整字节接口读取远端文件…"))
                .font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("editor-loading")
    }

    private var unavailableBody: some View {
        VStack(spacing: 10) {
            Image(systemName: model.openFailure == .binary ? "doc.badge.gearshape" : "exclamationmark.triangle")
                .font(.title2).foregroundStyle(.orange)
            Text(L("不能在此编辑器中编辑保存"))
                .font(.callout.weight(.semibold))
                .accessibilityIdentifier("editor-unavailable-title")
            Text(model.statusMessage ?? L("无法建立完整的 UTF-8 文本基线。"))
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.horizontal, 24)
                .accessibilityIdentifier("editor-unavailable-reason")
            if let detail = model.statusDetail, !detail.isEmpty {
                Text(detail).font(.caption2).foregroundStyle(.tertiary)
                    .lineLimit(3).textSelection(.enabled).padding(.horizontal, 24)
            }
            HStack(spacing: 10) {
                if let failure = model.openFailure,
                   [.failed, .disconnected, .noPermission].contains(failure) {
                    Button(L("重试读取")) { model.retryLoad() }
                        .accessibilityIdentifier("editor-retry-load")
                }
                if let onPreview, previewAllowed {
                    Button(L("只读预览")) { onPreview() }
                        .accessibilityIdentifier("editor-open-preview")
                } else if !previewAllowed && onDownload != nil {
                    Button(L("只读预览")) {}.disabled(true)
                        .help(L("文件超过 1 MiB 预览上限，只读预览也不显示正文；请下载查看。"))
                }
                if let onDownload {
                    Button(L("下载到本机…")) { onDownload() }
                        .accessibilityIdentifier("editor-download")
                }
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("editor-unavailable")
    }

    // MARK: Banners & prompt bars

    @ViewBuilder private var banners: some View {
        let contextWarning = contextBannerText
        if let contextWarning {
            HStack(spacing: 8) {
                Image(systemName: "link.badge.plus").foregroundStyle(.secondary)
                Text(contextWarning).font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Color.secondary.opacity(0.08))
            .accessibilityIdentifier("editor-context-banner")
        }

        switch model.savePhase {
        case .conflict:
            bannerBar(identifier: "editor-conflict-banner", color: .orange) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.statusMessage ?? L("保存冲突")).font(.caption.weight(.semibold))
                        if let detail = model.statusDetail {
                            Text(detail).font(.caption2).foregroundStyle(.secondary)
                                .lineLimit(2).textSelection(.enabled)
                                .accessibilityIdentifier("editor-status-detail")
                        }
                    }
                    Spacer(minLength: 6)
                    Button(L("查看差异")) { model.showDiff() }
                        .accessibilityIdentifier("editor-conflict-diff")
                    Button(L("保留草稿")) { model.keepDraft() }
                        .accessibilityIdentifier("editor-conflict-keep")
                    Button(L("重新加载")) { model.requestReload() }
                        .accessibilityIdentifier("editor-conflict-reload")
                }
            }
        case .unconfirmed:
            bannerBar(identifier: "editor-unconfirmed-banner", color: .orange) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.statusMessage ?? L("结果待确认")).font(.caption.weight(.semibold))
                        if let detail = model.statusDetail {
                            Text(detail).font(.caption2).foregroundStyle(.secondary)
                                .lineLimit(2).textSelection(.enabled)
                        }
                    }
                    Spacer(minLength: 6)
                    Button(L("只读核对")) { model.reconcileReadOnly() }
                        .disabled(model.checkingRead)
                        .accessibilityIdentifier("editor-verify-readonly")
                    Button(L("保留草稿")) { model.keepDraft() }
                        .accessibilityIdentifier("editor-unconfirmed-keep")
                    Button(L("重新加载")) { model.requestReload() }
                        .accessibilityIdentifier("editor-unconfirmed-reload")
                }
            }
        case .failed:
            bannerBar(identifier: "editor-failed-banner", color: .red) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.statusMessage ?? L("保存失败")).font(.caption.weight(.semibold))
                        if let detail = model.statusDetail, !detail.isEmpty {
                            Text(detail).font(.caption2).foregroundStyle(.secondary)
                                .lineLimit(3).textSelection(.enabled)
                                .accessibilityIdentifier("editor-failure-detail")
                        }
                    }
                    Spacer(minLength: 6)
                    Button(L("保留草稿")) { model.keepDraft() }
                        .accessibilityIdentifier("editor-failed-keep")
                }
            }
        case .idle, .saving:
            if model.limitExceededForDraft {
                bannerBar(identifier: "editor-limit-warning", color: .orange) {
                    Text(isLocal ? L("草稿已超过 5 MiB 编辑上限。请精简草稿后保存。")
                                 : L("草稿已超过 5 MiB 编辑上限，保存已停用，未发送任何内容。请精简草稿，或下载后在本地处理。"))
                        .font(.caption)
                    Spacer()
                }
            } else if let message = model.statusMessage, model.statusTone == .info || model.isDirty == false {
                Text(message)
                    .font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).padding(.horizontal, 10).padding(.vertical, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("editor-save-note")
            }
        }
    }

    private var contextBannerText: String? {
        if !model.sourcePaneAlive {
            if isLocal { return L("来源窗格已关闭。草稿仍绑定打开时的本机路径。") }
            return L("来源终端窗格已关闭或连接已更换。草稿已完整保留；保存仍绑定原主机路由与绝对路径。")
        }
        if !model.instanceCurrent {
            return L("daemon 实例已变化。草稿已保留，但已禁止写入，以免保存到不同服务状态。")
        }
        if !model.routeCurrent {
            return L("主机连接路由已变化。草稿已保留，但已禁止写入，以免保存到其他目标。")
        }
        return nil
    }

    private func bannerBar<Content: View>(identifier: String, color: Color,
                                         @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) { content() }
            .buttonStyle(.bordered).controlSize(.small)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(color.opacity(0.10))
            .overlay(alignment: .bottom) { Divider() }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(identifier)
    }

    private var closeConfirmBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(model.closeConfirmationMessage)
                .font(.caption).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(L("取消")) { model.cancelClose() }
                .accessibilityIdentifier("editor-close-cancel")
            if model.canSave {
                Button(L("保存并关闭")) { model.saveAndClose() }
                    .accessibilityIdentifier("editor-close-save")
            }
            if model.canKeepForLater {
                Button(L("保留草稿并关闭")) { model.keepAndClose() }
                    .accessibilityIdentifier("editor-close-keep")
            }
            Button(L("放弃草稿并关闭"), role: .destructive) { model.confirmDiscardAndClose() }
                .tint(.red)
                .accessibilityIdentifier("editor-close-discard")
        }
        .buttonStyle(.bordered).controlSize(.small)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color.orange.opacity(0.12))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("editor-close-confirm-bar")
    }

    private var reloadConfirmBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.clockwise.circle").foregroundStyle(.orange)
            Text(isLocal ? L("重新加载会用本机文件的当前内容替换草稿，未保存修改将丢失。确定重新加载？")
                         : L("重新加载会用远端当前完整内容替换当前草稿，未保存修改将丢失。确定重新加载？"))
                .font(.caption)
            Spacer(minLength: 8)
            Button(L("取消")) { model.cancelReload() }
                .accessibilityIdentifier("editor-reload-cancel")
            Button(L("重新加载并替换草稿")) { model.confirmReload() }
                .tint(.orange)
                .accessibilityIdentifier("editor-reload-confirm")
        }
        .buttonStyle(.bordered).controlSize(.small)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color.orange.opacity(0.10))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("editor-reload-confirm-bar")
    }

    // MARK: Editor & footer

    private var textBody: some View {
        RemoteEditorTextPane(model: model)
            .id(model.id)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .layoutPriority(1)
            .onAppear {
                DispatchQueue.main.async { model.focusText() }
            }
    }

    private var limitByteLabel: String {
        ByteCountFormatter.string(fromByteCount: Int64(RemoteEditorLimits.maxBytes), countStyle: .file)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                Text("\(ByteCountFormatter.string(fromByteCount: Int64(clamping: model.currentByteCount), countStyle: .file))")
                    .monospacedDigit()
                    .accessibilityIdentifier("editor-byte-count")
                Text(L("上限 \(limitByteLabel)"))
                    .foregroundStyle(.secondary)
                Text(model.encoding.newline == "\r\n" ? L("换行 CRLF") : L("换行 LF"))
                    .foregroundStyle(.secondary)
                Spacer()
                RemoteEditorCursorLabel(model: model)
                if model.isSaving { ProgressView().controlSize(.mini) }
            }
            .font(.caption2).foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.vertical, 3)
        }
    }

    // MARK: Conflict diff

    private var diffBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(isLocal ? L("只读对比：本机文件与草稿") : L("只读对比：远端当前 vs 本地草稿"))
                    .font(.caption.weight(.semibold))
                if let summary = model.diffSummary {
                    Text(L("新增 \(summary.added) 行 · 删除 \(summary.removed) 行"))
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityIdentifier("editor-diff-summary")
                    if summary.capped {
                        Text(L("（大段改动已省略逐行匹配）")).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(isLocal ? L("以本机文件为基线保留草稿") : L("以远端为基线保留草稿")) {
                    model.adoptRemoteBaselineKeepingDraft()
                }
                    .disabled(!model.canAdoptDiffBaseline)
                    .help(isLocal ? L("采用当前本机版本并保留草稿，稍后可手动保存")
                                  : L("只把版本基线更新到刚读取的远端内容，保留草稿文字；不会立即写入"))
                    .accessibilityIdentifier("editor-diff-adopt")
                Button(L("返回编辑")) { model.dismissDiff() }
                    .accessibilityIdentifier("editor-diff-back")
            }
            .buttonStyle(.bordered).controlSize(.small)
            .padding(8)
            Divider()
            if model.diffLoading {
                VStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(isLocal ? L("正在读取本机文件…") : L("正在只读读取远端当前内容…")).font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = model.diffError {
                VStack(spacing: 8) {
                    Text(error).font(.caption).foregroundStyle(.orange).padding(.horizontal, 20)
                    Button(L("重新只读对比")) { model.showDiff() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("editor-diff-error")
            } else if let summary = model.diffSummary {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(summary.lines) { row in
                            HStack(alignment: .top, spacing: 6) {
                                Text(row.kind == .added ? "+" : row.kind == .removed ? "-" : " ")
                                    .frame(width: 12, alignment: .center)
                                Text(row.text.isEmpty ? " " : row.text)
                                    .textSelection(.enabled)
                            }
                            .font(.system(size: CGFloat(AppearancePreferences.shared.terminalFontSize), design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8).padding(.vertical, 1)
                            .background(row.kind == .added ? Color.green.opacity(0.14)
                                        : row.kind == .removed ? Color.red.opacity(0.14) : Color.clear)
                        }
                    }
                }
                .accessibilityIdentifier("editor-diff-scroll")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("editor-diff-pane")
    }
}

private struct RemoteEditorCursorLabel: View {
    let model: RemoteDraftModel

    var body: some View {
        let position = model.editorPosition
        Text(L("行 \(position.line)，列 \(position.column)"))
            .monospacedDigit()
            .accessibilityIdentifier("editor-cursor-position")
    }
}

// MARK: - Native text editor

struct RemoteEditorTextPane: NSViewRepresentable {
    let model: RemoteDraftModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> RemoteEditorDocumentView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor.textBackgroundColor
        scroll.scrollerStyle = .overlay
        scroll.setAccessibilityIdentifier("editor-scroll")

        let textView = RemoteEditorTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 240))
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFontPanel = false
        textView.usesFindBar = false
        textView.usesFindPanel = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.drawsBackground = true
        textView.backgroundColor = NSColor.textBackgroundColor
        textView.textColor = NSColor.textColor
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = []
        textView.textContainer?.lineFragmentPadding = 2
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.heightTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                       height: CGFloat.greatestFiniteMagnitude)
        applyFont(to: textView)
        textView.isEditable = model.isTextEditable
        textView.string = model.text
        textView.setAccessibilityIdentifier("remote-editor-text")
        textView.setAccessibilityRole(.textArea)
        scroll.documentView = textView

        let document = RemoteEditorDocumentView(scroll: scroll, textView: textView)
        context.coordinator.attach(document: document)
        context.coordinator.lastDocumentRevision = model.documentRevision
        return document
    }

    func updateNSView(_ document: RemoteEditorDocumentView, context: Context) {
        let scroll = document.scroll
        let textView = document.textView
        textView.newline = model.encoding.newline
        textView.isEditable = model.isTextEditable
        applyFont(to: textView)

        if context.coordinator.lastDocumentRevision != model.documentRevision {
            context.coordinator.lastDocumentRevision = model.documentRevision
            textView.string = model.text
            applyFont(to: textView)
            let length = (textView.string as NSString).length
            textView.setSelectedRange(NSRange(location: min(model.selectedRange.location, length), length: 0))
            textView.undoManager?.removeAllActions()
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            model.refreshUndoState()
        } else if !textView.hasMarkedText(), !textView.string.utf8.elementsEqual(model.text.utf8) {
            // Programmatic model update (e.g. test harness updateText) not yet
            // reflected in the text storage. Compare UTF-8 bytes, never `==`
            // (Swift `==` treats NFC/NFD as equal and would drop byte changes).
            let selection = textView.selectedRange()
            textView.string = model.text
            applyFont(to: textView)
            let length = (textView.string as NSString).length
            textView.setSelectedRange(NSRange(
                location: min(selection.location, length),
                length: min(selection.length, max(0, length - min(selection.location, length)))))
        }
    }

    static func dismantleNSView(_ nsView: RemoteEditorDocumentView, coordinator: Coordinator) {
        coordinator.dismantle()
    }

    private func applyFont(to textView: NSTextView) {
        let size = CGFloat(AppearancePreferences.shared.terminalFontSize)
        let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        if textView.font != font { textView.font = font }
        textView.typingAttributes = [.font: font, .foregroundColor: NSColor.textColor]
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate, @preconcurrency NSTextStorageDelegate {
        let model: RemoteDraftModel
        weak var document: RemoteEditorDocumentView?
        var lastDocumentRevision: UInt64 = 0
        private var observations: [NSObjectProtocol] = []
        private var cursorUpdatePending = false

        init(model: RemoteDraftModel) {
            self.model = model
        }

        func attach(document: RemoteEditorDocumentView) {
            self.document = document
            let textView = document.textView
            model.textView = textView
            textView.delegate = self
            textView.textStorage?.delegate = self
            let length = textView.textStorage?.length ?? 0
            let start = min(model.selectedRange.location, length)
            textView.setSelectedRange(NSRange(location: start, length: min(model.selectedRange.length, length - start)))
            scheduleCursorUpdate()
            textView.newline = model.encoding.newline
            textView.onEscape = { [weak self] in self?.model.handleEscape() }
            textView.transformInsertion = { [weak self] inserted in
                self?.model.encoding.normalizeInsertedNewlines(inserted) ?? inserted
            }
            observations.append(NotificationCenter.default.addObserver(
                forName: .appearancePreferencesChanged, object: nil, queue: .main
            ) { [weak textView] _ in
                Task { @MainActor [weak textView] in
                    guard let textView else { return }
                    let size = CGFloat(AppearancePreferences.shared.terminalFontSize)
                    let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
                    textView.font = font
                    textView.typingAttributes = [.font: font, .foregroundColor: NSColor.textColor]
                }
            })
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            model.updateText(textView.string)
            model.selectedRange = textView.selectedRange()
            model.refreshUndoState()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            model.selectedRange = textView.selectedRange()
            model.refreshUndoState()
            scheduleCursorUpdate()
        }

        func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorage.EditActions,
                         range editedRange: NSRange, changeInLength delta: Int) {
            guard editedMask.contains(.editedCharacters) else { return }
            document?.charactersDidChange(in: textStorage, range: editedRange, changeInLength: delta)
            scheduleCursorUpdate()
        }

        private func scheduleCursorUpdate() {
            guard !cursorUpdatePending else { return }
            cursorUpdatePending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.cursorUpdatePending = false
                guard let document = self.document else { return }
                self.model.updateEditorPosition(document.cursorPosition())
            }
        }

        func dismantle() {
            for observation in observations { NotificationCenter.default.removeObserver(observation) }
            observations.removeAll()
            guard let document else { return }
            document.dismantle()
            document.textView.delegate = nil
            document.textView.textStorage?.delegate = nil
            if model.textView === document.textView { model.textView = nil }
            self.document = nil
        }
    }
}

@MainActor
final class RemoteEditorTextView: NSTextView {
    var newline: String = "\n"
    var onEscape: (() -> Void)?
    var onFind: (() -> Void)?
    var transformInsertion: ((String) -> String)?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        if event.keyCode == 53, modifiers.isEmpty, !hasMarkedText() {
            onEscape?()
            return
        }
        if event.keyCode == 48, modifiers.isEmpty, !hasMarkedText() {
            insertText("\t", replacementRange: selectedRange())
            return
        }
        super.keyDown(with: event)
    }

    override func insertNewline(_ sender: Any?) {
        insertText(newline, replacementRange: selectedRange())
    }

    override func paste(_ sender: Any?) {
        guard let raw = NSPasteboard.general.string(forType: .string) else {
            super.paste(sender)
            return
        }
        let normalized = transformInsertion?(raw) ?? raw
        insertText(normalized, replacementRange: selectedRange())
    }

    override func pasteAsPlainText(_ sender: Any?) { paste(sender) }
    override func pasteAsRichText(_ sender: Any?) { paste(sender) }
}
