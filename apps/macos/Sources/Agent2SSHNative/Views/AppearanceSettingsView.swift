import AppKit
import SwiftUI

/// Settings → 外观 (PM26). Language, interface theme, terminal palette and
/// terminal font and size. All apply immediately through AppearancePreferences
/// and persist in their own document; layout preferences are never touched.
struct AppearanceSettingsView: View {
    let workspace: Workspace
    @State private var prefs = AppearancePreferences.shared
    @State private var fonts: [TerminalFont] = []
    @State private var choosingFont = false

    private var languageBinding: Binding<AppearanceLanguage> {
        Binding(get: { prefs.language }, set: { prefs.setLanguage($0) })
    }
    private var themeBinding: Binding<AppearanceTheme> {
        Binding(get: { prefs.theme }, set: { prefs.setTheme($0) })
    }
    private var paletteBinding: Binding<TerminalPaletteChoice> {
        Binding(get: { prefs.terminalPalette }, set: { prefs.setTerminalPalette($0) })
    }
    private var fontSizeBinding: Binding<Int> {
        Binding(get: { prefs.terminalFontSize }, set: { _ = prefs.setTerminalFontSize($0) })
    }

    var body: some View {
        SettingsScrollReader {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    languageSection
                    themeSection.settingsAnchor(.interfaceTheme)
                    terminalFontSection
                    terminalPaletteSection
                    footer
                }
                .padding(18)
            }
        }
        .onAppear { fonts = TerminalFont.installed() }
        .background(.background)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("appearance-settings")
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(L("外观")).font(.headline)
            Spacer()
            Label(stateText, systemImage: stateIcon)
                .font(.caption)
                .foregroundStyle(prefs.state == .saved ? Color.secondary : Color.orange)
                .accessibilityIdentifier("appearance-state")
        }
    }

    private var stateText: String {
        switch prefs.state {
        case .saved: L("外观偏好已保存")
        case .sessionOnly: L("仅本次有效：无法写入外观偏好")
        case .recovered: L("外观偏好已损坏，已恢复默认值")
        }
    }
    private var stateIcon: String {
        switch prefs.state {
        case .saved: "checkmark.circle"
        case .sessionOnly: "exclamationmark.circle"
        case .recovered: "arrow.counterclockwise.circle"
        }
    }

    // MARK: Language

    private var languageSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label(L("界面语言"), systemImage: "globe").font(.callout.weight(.medium))
                Picker(L("界面语言"), selection: languageBinding) {
                    ForEach(AppearanceLanguage.allCases) { language in
                        Text(language.title).tag(language)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("appearance-language")
                Text(L("切换立即生效，无需重启，不会重建 SSH 连接、不会关闭终端标签或丢失输入草稿。远端输出、主机名、文件名、命令原文、审计原文与协议字段保持原样。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Interface theme

    private var themeSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label(L("界面主题"), systemImage: "circle.lefthalf.filled").font(.callout.weight(.medium))
                Picker(L("界面主题"), selection: themeBinding) {
                    ForEach(AppearanceTheme.allCases) { theme in
                        Text(theme.title).tag(theme)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .accessibilityIdentifier("appearance-theme")
                NativeThemePreview(theme: prefs.theme)
                    .frame(maxWidth: 396)
                    .frame(height: 70)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L("界面主题预览"))
                    .accessibilityValue(prefs.theme.title)
                    .accessibilityIdentifier("appearance-theme-preview")
                Text(L("切换界面背景、侧栏、弹层和强调色。终端配色可单独选择。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Terminal font

    private var fontTitle: String {
        guard let id = prefs.terminalFontID else { return L("系统等宽字体") }
        return fonts.first(where: { $0.id == id })?.name ?? L("系统等宽字体")
    }

    private var fontPicker: some View {
        let installed = fonts
        return HStack {
            Text(L("终端字体")).font(.callout.weight(.medium))
            Spacer()
            Button {
                choosingFont = true
            } label: {
                HStack {
                    Text(fontTitle)
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
            }
            .accessibilityIdentifier("appearance-font")
            .popover(isPresented: $choosingFont) {
                TerminalFontPicker(fonts: installed, selection: prefs.terminalFontID) { id in
                    prefs.setTerminalFontID(id)
                    choosingFont = false
                }
            }
        }
    }

    private var terminalFontSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                fontPicker.settingsAnchor(.terminalFont)
                if let id = prefs.terminalFontID, !fonts.contains(where: { $0.id == id }) {
                    Text(L("所选字体不可用，已使用系统等宽字体。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Text(L("终端字号")).font(.callout.weight(.medium))
                    Spacer()
                    Picker(L("终端字号"), selection: fontSizeBinding) {
                        ForEach(AppearanceLimits.fontSizes, id: \.self) { size in
                            Text("\(size) pt").tag(size)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .accessibilityIdentifier("appearance-font-size")
                    Stepper(L("终端字号"), value: fontSizeBinding, in: AppearanceLimits.fontSizes)
                        .labelsHidden()
                        .accessibilityIdentifier("appearance-font-size-stepper")
                }
                .settingsAnchor(.fontSize)
                Text(L("字体与字号即时应用于终端和回放。网格变化时自动调整远端终端大小。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("appearance-font-note")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Terminal palette

    private var terminalPaletteSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L("终端配色")).font(.callout.weight(.medium))
                    Spacer()
                    Picker(L("终端配色"), selection: paletteBinding) {
                        ForEach(TerminalPaletteChoice.allCases) { choice in
                            Text(choice.title).tag(choice)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .accessibilityIdentifier("appearance-terminal-palette")
                }
                .settingsAnchor(.terminalPalette)
                TerminalSample()
                    .frame(height: max(82, 3 * prefs.terminalMetrics().cellHeight + 16))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L("终端配色预览"))
                    .accessibilityIdentifier("appearance-palette-preview")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var footer: some View {
        HStack {
            Button(L("恢复默认设置"), systemImage: "arrow.counterclockwise") {
                prefs.restoreDefaults()
            }
            .accessibilityIdentifier("appearance-reset")
            Spacer()
            Text(L("独立保存于外观偏好；不写入布局偏好、SSH 主机配置或 WebDAV 业务配置。"))
                .font(.caption2).foregroundStyle(.tertiary)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct TerminalFontPicker: View {
    let fonts: [TerminalFont]
    let selection: String?
    let select: (String?) -> Void
    @State private var query = ""

    var body: some View {
        VStack(spacing: 8) {
            TextField(L("搜索等宽字体"), text: $query)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("appearance-font-search")
            ScrollView {
                VStack(spacing: 2) {
                    option(nil, name: L("系统等宽字体"))
                    ForEach(fonts.filter { $0.matches(query) }) { font in
                        option(font.id, name: font.name)
                    }
                }
            }
            .frame(height: 230)
        }
        .padding(12)
        .frame(width: 290)
    }

    private func option(_ id: String?, name: String) -> some View {
        Button { select(id) } label: {
            HStack {
                Text(name)
                Spacer()
                if selection == id { Image(systemName: "checkmark") }
            }
            .padding(6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("appearance-font-\(id ?? "system")")
    }
}

/// A read-only VT sample. The replay view observes the same appearance changes
/// as a live pane, including changes to the display backing scale.
private struct TerminalSample: NSViewRepresentable {
    func makeNSView(context: Context) -> ReplayTerminalView {
        let view = ReplayTerminalView(cols: 60, rows: 3)
        view.feed(Data(("\u{1b}[1;32m$\u{1b}[0m  echo  中文  🙂  e\u{301}\r\n" +
            "\u{1b}[31mred  \u{1b}[33myellow  \u{1b}[34mblue  \u{1b}[3;35mitalic\u{1b}[0m\r\n" +
            "\u{1b}[7m  0123456789  \u{1b}[0m  ────  ").utf8))
        return view
    }

    func updateNSView(_ nsView: ReplayTerminalView, context: Context) {}
}
