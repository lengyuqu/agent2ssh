import SwiftUI

/// "布局与工具栏" — the single place every region can be folded, plus the three
/// modes, the two sizes and the edge-preview switch. Changing a switch applies
/// immediately; "完成" only closes the sheet.
struct LayoutPalette: View {
    @Bindable var layout: LayoutPreferences
    @Environment(\.dismiss) private var dismiss

    @State private var escapeMonitor: Any?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    modes
                    persistenceNote
                    ForEach(LayoutRegion.collapsibleGroups, id: \.self) { group in
                        section(group)
                    }
                    sizes
                }
                .padding(16)
            }
            // A short fade at the fold says there is more below, which the
            // fixed-height version never showed: the last switch simply ended.
            .overlay(alignment: .bottom) {
                LinearGradient(colors: [Color(nsColor: .windowBackgroundColor).opacity(0),
                                        Color(nsColor: .windowBackgroundColor)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 16)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            Divider()
            footer
        }
        // The height follows the content between a floor and a ceiling instead
        // of being pinned to 620: with 17 switches plus the size controls the
        // natural height is taller than 620, and the old fixed frame clipped
        // the last rows with no hint that anything was below them.
        .frame(width: 420)
        .frame(minHeight: 420, idealHeight: 680, maxHeight: 680)
        .background(NativeAppColors.raised)
        // A popover's content is not exposed to assistive technology unless it
        // is declared as a container of accessible children.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("layout-palette")
        .onAppear(perform: installEscapeMonitor)
        .onDisappear {
            if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
            escapeMonitor = nil
        }
    }

    // A transient popover can leave the SSH input view as first responder.
    // Its keyDown would send Escape to the PTY before cancelAction can run.
    private func installEscapeMonitor() {
        guard escapeMonitor == nil, let host = NSApp.mainWindow else { return }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak host] event in
            guard let host, event.window === host, host.attachedSheet == nil, NSApp.modalWindow == nil,
                  Self.dismissesFromTerminal(event.keyCode, modifiers: event.modifierFlags,
                                             responder: host.firstResponder) else { return event }
            dismiss()
            return nil
        }
    }

    static func dismissesFromTerminal(_ code: UInt16, modifiers: NSEvent.ModifierFlags,
                                      responder: NSResponder?) -> Bool {
        PaletteEventRouter.paletteKey(forKeyCode: code, modifiers: modifiers) == .escape
            && responder is TerminalInputView && !NativeKeyboardInput.hasMarkedText(responder)
    }

    private var header: some View {
        HStack {
            Text(L("布局与工具栏")).font(.headline)
            Spacer()
            Button { dismiss() } label: {
                Image(systemName: "xmark").frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel(L("关闭布局设置"))
            .accessibilityIdentifier("layout-close")
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var modes: some View {
        HStack(spacing: 6) {
            ForEach(LayoutMode.allCases) { mode in
                Button {
                    if mode == .focus { layout.toggleFocus() }
                    else { layout.select(mode) }
                } label: {
                    VStack(spacing: 3) {
                        Label(mode == .focus && layout.mode == .focus ? L("退出专注") : mode.title,
                              systemImage: mode.icon)
                            .font(.callout.weight(.medium))
                        Text(mode.shortcut).font(.caption2).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(layout.mode == mode ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 7))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(layout.mode == mode ? Color.accentColor.opacity(0.7) : .clear)
                    }
                }
                .buttonStyle(.plain)
                .help(mode.hint)
                .accessibilityAddTraits(layout.mode == mode ? [.isSelected] : [])
                .accessibilityIdentifier("layout-mode-\(mode.rawValue)")
            }
        }
    }

    @ViewBuilder private var persistenceNote: some View {
        let (icon, text) = switch layout.state {
        case .saved: ("checkmark.circle", L("按模式自动保存 · \(layout.mode.shortcut)"))
        case .sessionOnly: ("exclamationmark.circle", L("仅本次有效，布局偏好无法写入"))
        case .recovered: ("arrow.counterclockwise.circle", L("旧偏好不可用，已回到默认布局"))
        }
        Label(text, systemImage: icon)
            .font(.caption)
            .foregroundStyle(layout.state == .saved ? Color.secondary : .orange)
            .accessibilityIdentifier("layout-persistence")
    }

    private func section(_ group: String) -> some View {
        let regions = LayoutRegion.collapsibleCases.filter { $0.group == group }
        return VStack(alignment: .leading, spacing: 6) {
            Text(group).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 6) {
                ForEach(regions) { region in
                    switchRow(region)
                }
            }
        }
    }

    /// A label-plus-switch row laid out by hand. `Toggle` sizes to its content
    /// and floats in a grid cell; an explicit `Spacer` keeps every label on the
    /// column's leading edge so the two columns read as a table.
    private func switchRow(_ region: LayoutRegion) -> some View {
        let shown = layout.shown(region)
        let blocked = layout.blockedByParent(region)
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(region.title).font(.callout)
                    .foregroundStyle(shown ? Color.primary : .secondary)
                if let blocked {
                    Text(L("展开\(blocked.title)后生效")).font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            Toggle("", isOn: Binding(get: { shown }, set: { layout.set(region, shown: $0) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .accessibilityLabel(region.title)
                .accessibilityIdentifier("layout-switch-\(region.rawValue)")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sizes: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("尺寸与操作")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            HStack {
                Text(L("侧栏宽度")).font(.callout).frame(width: 66, alignment: .leading)
                Slider(value: Binding(get: { layout.profile.width },
                                      set: { layout.setWidth($0) }),
                       in: LayoutLimits.sidebarWidth, step: 2)
                    .accessibilityLabel(L("侧栏宽度"))
                    .accessibilityIdentifier("layout-width")
                Text("\(Int(layout.profile.width)) pt")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .trailing)
            }
            HStack {
                Text(L("文件高度")).font(.callout).frame(width: 66, alignment: .leading)
                Slider(value: Binding(get: { layout.profile.height },
                                      set: { layout.setHeight($0) }),
                       in: LayoutLimits.fileHeight, step: 0.01)
                    .accessibilityLabel(L("文件高度"))
                    .accessibilityIdentifier("layout-height")
                Text("\(Int((layout.profile.height * 100).rounded()))%")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .trailing)
            }
            Toggle(L("靠近边缘预览"), isOn: Binding(get: { layout.profile.edgePreview },
                                            set: { layout.setEdgePreview($0) }))
                .toggleStyle(.switch).controlSize(.mini)
                .help(L("指针靠近窗口边缘时临时显示对应面板，不改变布局偏好"))
                .accessibilityIdentifier("layout-edge-preview")
            Text(L("面板收起时，内部工具栏的设置仍会保留。"))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var footer: some View {
        HStack {
            Button {
                layout.restoreDefaults()
            } label: {
                Label(L("恢复\(layout.mode.title)默认"), systemImage: "arrow.counterclockwise")
            }
            .help(L("只重置当前模式的开关、尺寸与分组折叠"))
            .accessibilityIdentifier("layout-reset")
            Spacer()
            Button(L("完成")) { dismiss() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("layout-done")
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
    }
}
