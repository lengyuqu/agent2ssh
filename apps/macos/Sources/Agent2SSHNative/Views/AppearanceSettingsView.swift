import AppKit
import SwiftUI

/// Settings → 外观 (PM26). Language, interface theme, terminal palette and
/// terminal font size. All four apply immediately through AppearancePreferences
/// and persist in their own document; layout preferences are never touched.
struct AppearanceSettingsView: View {
    let workspace: Workspace
    @State private var prefs = AppearancePreferences.shared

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
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                languageSection
                themeSection
                terminalFontSection
                terminalPaletteSection
                footer
            }
            .padding(18)
        }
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
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("appearance-theme")
                Text(L("即时切换窗口、弹层、菜单与侧栏的明暗外观；选择「跟随系统」时随系统外观变化。终端配色与界面主题分别设置。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Terminal font size

    private var terminalFontSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label(L("终端字号"), systemImage: "textformat.size").font(.callout.weight(.medium))
                Picker(L("终端字号"), selection: fontSizeBinding) {
                    ForEach(AppearanceLimits.fontSizes, id: \.self) { size in
                        Text("\(size) pt").tag(size)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("appearance-font-size")
                Text(L("当前 \(prefs.terminalFontSize) pt。切换后立即重新计算终端网格并通过现有连接通知远端调整 PTY 大小；不会重连 SSH、不会重建 PTY、不会清除回滚历史或终止正在运行的命令。录制回放同步使用该字号。"))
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
                Label(L("终端配色"), systemImage: "paintpalette").font(.callout.weight(.medium))
                Picker(L("终端配色"), selection: paletteBinding) {
                    ForEach(TerminalPaletteChoice.allCases) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("appearance-terminal-palette")
                palettePreview
                Text(L("配色只改变终端和回放的本机显示，不修改终端字节流，不影响复制内容与审计内容；高对比模式会提高前景与背景的对比度。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var palettePreview: some View {
        let systemDark = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let resolved = TerminalPalette.resolve(prefs.terminalPalette, systemIsDark: systemDark)
        return HStack(spacing: 8) {
            ForEach(previewSamples, id: \.name) { sample in
                VStack(alignment: .leading, spacing: 2) {
                    Text("$ \(sample.name)").font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Color(nsColor: resolved.adjustedForeground(
                            NSColor(paletteRGB: sample.rgb), against: resolved.backgroundNSColor)))
                }
                .padding(.horizontal, 6).padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: resolved.backgroundNSColor), in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.12)))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("终端配色预览"))
        .accessibilityIdentifier("appearance-palette-preview")
    }

    private var previewSamples: [(name: String, rgb: (r: UInt8, g: UInt8, b: UInt8))] {
        [("ok", (80, 200, 120)), ("warn", (230, 180, 60)), ("error", (235, 90, 90))]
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
