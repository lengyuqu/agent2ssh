import SwiftUI

enum SettingsSearchTarget: String, CaseIterable, Hashable, Sendable {
    case fontSize = "font-size"
    case terminalFont = "terminal-font"
    case interfaceTheme = "interface-theme"
    case terminalPalette = "terminal-palette"
    case systemNotifications = "system-notifications"
    case webhook
    case proxies
    case webdav
    case remoteServices = "remote-services"
    case algorithms
    case mcp
    case cli
    case skills

    var section: SettingsSection {
        switch self {
        case .fontSize, .terminalFont, .interfaceTheme, .terminalPalette: .appearance
        case .systemNotifications, .webhook: .notifications
        case .proxies: .proxies
        case .webdav: .configSync
        case .remoteServices: .diagnostics
        case .algorithms: .connection
        case .mcp, .cli, .skills: .integrations
        }
    }

    var title: String {
        switch self {
        case .fontSize: L("终端字号")
        case .terminalFont: L("终端字体")
        case .interfaceTheme: L("界面主题")
        case .terminalPalette: L("终端配色")
        case .systemNotifications: L("系统通知")
        case .webhook: "Webhook"
        case .proxies: L("SSH 代理配置")
        case .webdav: "WebDAV"
        case .remoteServices: L("远程服务")
        case .algorithms: L("SSH 算法偏好")
        case .mcp: L("MCP 客户端")
        case .cli: L("命令行工具")
        case .skills: "Skills"
        }
    }

    var requiredCapability: AgentCapability? {
        switch self {
        case .webdav: .webdavSync
        case .mcp: .mcp
        case .cli: .cliPath
        case .skills: .skills
        default: nil
        }
    }

    // Keep both languages searchable regardless of the current UI language.
    var keywords: String {
        switch self {
        case .fontSize: "终端字号 字体大小 字号 font size text size terminal"
        case .terminalFont: "终端字体 等宽 字体 terminal font typeface monospace"
        case .interfaceTheme: "界面主题 主题 浅色 深色 午夜指挥舱 interface theme light dark midnight ops dracula nord solarized"
        case .terminalPalette: "终端配色 配色 颜色 terminal colors colours palette theme"
        case .systemNotifications: "系统通知 macOS 通知 桌面通知 system notifications native notification alerts"
        case .webhook: "Webhook URL 通知 回调 notification callback"
        case .proxies: "SSH 代理 跳板 SOCKS HTTP SSH proxy proxies jump"
        case .webdav: "WebDAV DAV 同步 备份 sync backup"
        case .remoteServices: "远程服务 远程 daemon 注册 管理 remote service daemon management registry"
        case .algorithms: "SSH 算法 高级连接 密钥交换 加密 KEX cipher algorithms advanced"
        case .mcp: "MCP 客户端 集成 注册 绑定 提示词 自行接入 回报 client integration registration rebind prompt harness"
        case .cli: "CLI PATH 命令行工具 命令行 command line shell terminal"
        case .skills: "Skills Skill 技能 Agent 集成 安装 提示词 自行接入 回报 agent integration install prompt harness"
        }
    }
}

struct SettingsSearchResult: Identifiable, Equatable {
    let section: SettingsSection
    var target: SettingsSearchTarget? = nil

    var id: String { target?.rawValue ?? "section-\(section.rawValue)" }

    static func matches(_ query: String, in sections: [SettingsSection],
                        targetAvailable: (SettingsSearchTarget) -> Bool = { _ in true },
                        sectionTitles: (SettingsSection) -> [String]) -> [Self] {
        let words = query.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return [] }

        let controls = SettingsSearchTarget.allCases.compactMap { target in
            sections.contains(target.section) && targetAvailable(target) && matches(words, in: target.keywords)
                ? Self(section: target.section, target: target) : nil
        }
        let pages = sections.compactMap { section -> Self? in
            guard !controls.contains(where: { $0.section == section }) else { return nil }
            return matches(words, in: ([section.rawValue] + sectionTitles(section)).joined(separator: " "))
                ? Self(section: section) : nil
        }
        return controls + pages
    }

    private static func matches(_ words: [Substring], in text: String) -> Bool {
        words.allSatisfy {
            text.range(of: String($0), options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
        }
    }
}

struct SettingsSearchSelection {
    private(set) var id: SettingsSearchResult.ID?

    func selected(in results: [SettingsSearchResult], requestedID: SettingsSearchResult.ID? = nil) -> SettingsSearchResult? {
        let selection = requestedID ?? id
        return results.first { $0.id == selection }
    }

    mutating func reconcile(with results: [SettingsSearchResult]) {
        if selected(in: results) == nil { id = results.first?.id }
    }

    mutating func move(_ offset: Int, in results: [SettingsSearchResult]) {
        guard !results.isEmpty else {
            id = nil
            return
        }
        guard let index = results.firstIndex(where: { $0.id == id }) else {
            id = results.first?.id
            return
        }
        id = results[min(max(index + offset, 0), results.count - 1)].id
    }
}

struct SettingsLocation: Equatable, Sendable {
    let target: SettingsSearchTarget
    let id = UUID()
}

private struct SettingsLocationKey: EnvironmentKey {
    static let defaultValue: SettingsLocation? = nil
}

extension EnvironmentValues {
    var settingsLocation: SettingsLocation? {
        get { self[SettingsLocationKey.self] }
        set { self[SettingsLocationKey.self] = newValue }
    }
}

extension View {
    /// Keep the scroll identifier independent of the control's existing AX ID.
    func settingsAnchor(_ target: SettingsSearchTarget) -> some View {
        modifier(SettingsAnchor(target: target))
    }
}

private struct SettingsAnchor: ViewModifier {
    @Environment(\.settingsLocation) private var location
    let target: SettingsSearchTarget

    func body(content: Content) -> some View {
        content
            .padding(4)
            .background {
                if location?.target == target {
                    RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(0.12))
                }
            }
            .id(target)
    }
}

struct SettingsScrollReader<Content: View>: View {
    @Environment(\.settingsLocation) private var location
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollViewReader { reader in
            content()
                .task(id: location) {
                    guard let location else { return }
                    // The destination can be in a page or disclosure that just appeared.
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    reader.scrollTo(location.target, anchor: .center)
                }
        }
    }
}
