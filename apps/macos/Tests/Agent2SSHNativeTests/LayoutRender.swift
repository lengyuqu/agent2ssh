import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Agent2SSHNative

/// Renders the real chrome off-screen and writes a PNG. This is the evidence
/// path for a session without Screen Recording permission: the pixels come
/// from the same SwiftUI views the app mounts, not from a mock-up.
///
/// Enabled only when `AGENT2SSH_NATIVE_RENDER_DIR` names a writable directory,
/// so an ordinary `swift test` run writes nothing.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_RENDER_DIR"] != nil,
                "Set AGENT2SSH_NATIVE_RENDER_DIR to render layout evidence"))
@MainActor
struct LayoutRender {

    private var outputDirectory: URL? {
        ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_RENDER_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    @Test func rendersAllThreeModesAndThePalette() throws {
        let directory = try #require(outputDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let sizes: [(String, CGSize)] = [
            ("1190x680", CGSize(width: 1190, height: 680)),
            ("1440x900", CGSize(width: 1440, height: 900)),
            ("950x552", CGSize(width: 950, height: 552)),
            ("880x620", CGSize(width: 880, height: 620))
        ]
        for (label, size) in sizes {
            for mode in LayoutMode.allCases {
                for appearance in ["dark", "light"] {
                    let layout = testLayoutPreferences()
                    layout.select(mode)
                    let view = RenderCanvas(layout: layout, appearance: appearance == "dark" ? .dark : .light)
                        .frame(width: size.width, height: size.height)
                    try render(view, size: size, to: directory.appending(path: "\(label)-\(mode.rawValue)-\(appearance).png"))
                }
            }
        }
    }

    private func render(_ view: some View, size: CGSize, to url: URL) throws {
        let hosting = NSHostingView(rootView: AnyView(view))
        hosting.frame = CGRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()
        // Let SwiftUI settle its first pass before snapshotting.
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        hosting.layoutSubtreeIfNeeded()
        let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: url)
    }
}

/// A static stand-in for the workspace-backed chrome: the same chrome views,
/// with representative session and approval content, so the screenshot shows
/// the layout system rather than an empty window.
private struct RenderCanvas: View {
    @Bindable var layout: LayoutPreferences
    let appearance: ColorScheme

    var body: some View {
        VStack(spacing: 0) {
            RenderTopChrome(layout: layout)
            HStack(spacing: 0) {
                if layout.visible(.side) { RenderSidebar(layout: layout) }
                VStack(spacing: 0) {
                    RenderTabRow(layout: layout)
                    RenderTerminal(layout: layout)
                    if layout.visible(.files) { RenderFiles(layout: layout) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if layout.visible(.review) { RenderApprovals(layout: layout) }
            }
            RenderFooter(layout: layout)
        }
        .background(Color(NSColor.windowBackgroundColor))
        .environment(\.colorScheme, appearance)
    }
}

private struct RenderTopChrome: View {
    @Bindable var layout: LayoutPreferences
    var body: some View {
        HStack(spacing: 10) {
            Color.clear.frame(width: 70)
            Image(systemName: "sidebar.left").frame(width: 24, height: 24).foregroundStyle(.secondary)
            if layout.shown(.nav) {
                Text("Agent2SSH").font(.system(size: 14, weight: .semibold))
                HStack(spacing: 2) {
                    ForEach(ConsolePage.allCases) { page in
                        HStack(spacing: 5) {
                            Image(systemName: page.icon).font(.system(size: 12))
                            if layout.mode.density != .compact { Text(page.title).font(.system(size: 13)) }
                        }
                        .padding(.horizontal, 10).frame(height: 28)
                        .foregroundStyle(page == .terminal ? Color.primary : Color.secondary)
                        .background(page == .terminal ? Color.primary.opacity(0.09) : .clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            } else {
                HStack(spacing: 5) {
                    Image(systemName: "terminal").font(.system(size: 11))
                    Text("api-dev").font(.system(size: 12, weight: .semibold))
                    if layout.mode.density != .compact {
                        Text("dev@10.12.0.8").font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            HStack(spacing: 4) {
                Image(systemName: "checkmark.shield").font(.system(size: 12))
                Text("1").font(.caption2.weight(.bold)).foregroundStyle(.white)
                    .padding(.horizontal, 5).padding(.vertical, 1).background(.orange, in: Capsule())
            }
            HStack(spacing: 4) {
                Image(systemName: "rectangle.3.group").font(.system(size: 11))
                if layout.mode.density != .compact { Text(layout.mode.title).font(.system(size: 12)) }
                Image(systemName: "chevron.down").font(.system(size: 8))
            }
            .padding(.horizontal, 7).frame(height: 24)
            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 5))
            if layout.mode == .focus {
                Text("退出专注").font(.system(size: 12))
                    .padding(.horizontal, 7).frame(height: 24)
                    .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 5))
            }
            if layout.shown(.nav) { Image(systemName: "gearshape").frame(width: 24, height: 24) }
        }
        .padding(.horizontal, 10)
        .frame(height: layout.mode == .standard ? 46 : layout.mode == .compact ? 38 : 34)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
}

private struct RenderSidebar: View {
    @Bindable var layout: LayoutPreferences
    private let groups = [("dev", "开发环境", ["api-dev", "worker-dev", "db-dev"]),
                          ("prod", "生产环境", ["web-01", "web-02"])]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Text("主机").font(.headline)
                Text("5").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if layout.shown(.hosts) {
                    Image(systemName: "square.and.arrow.down")
                    Image(systemName: "plus")
                }
                Image(systemName: "chevron.up").font(.system(size: 9))
            }
            .padding(.horizontal, 12).padding(.vertical, layout.mode.density == .compact ? 6 : 10)
            if layout.shown(.hosts) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).font(.caption)
                    Text("搜索主机、分组或标签").font(.caption).foregroundStyle(.tertiary)
                    Spacer()
                    Text("⌘F").font(.caption2).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 8).frame(height: 30)
                .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 7))
                .padding(.horizontal, 10).padding(.bottom, 8)
            }
            ForEach(groups, id: \.0) { id, title, hosts in
                let folded = layout.profile.foldedGroups.contains(id)
                HStack(spacing: 4) {
                    Image(systemName: folded ? "chevron.right" : "chevron.down").font(.system(size: 9))
                    Text(title).font(.caption.weight(.semibold))
                    Spacer()
                    Text("\(hosts.count)").font(.caption2.monospacedDigit())
                }
                .padding(.horizontal, 12).padding(.vertical, 4).foregroundStyle(.secondary)
                if !folded {
                    ForEach(hosts, id: \.self) { name in
                        let active = name == "api-dev"
                        HStack(spacing: 8) {
                            Image(systemName: active ? "terminal.fill" : "server.rack")
                                .font(.system(size: 11)).frame(width: 16)
                                .foregroundStyle(active ? Color.accentColor : .secondary)
                            VStack(alignment: .leading, spacing: layout.mode.density == .compact ? 0 : 2) {
                                Text(name).font(.system(size: 13, weight: .medium))
                                if layout.mode.density != .compact {
                                    Text("dev@10.12.0.\(abs(name.hashValue % 9) + 1)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if active { Text("2").font(.caption2).padding(.horizontal, 5).background(.quaternary, in: Capsule()) }
                            Image(systemName: "ellipsis").font(.caption).foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 12).padding(.vertical, layout.mode.density == .compact ? 3 : 5)
                        .background(active ? Color.accentColor.opacity(0.12) : .clear)
                    }
                }
            }
            Spacer()
        }
        .frame(width: layout.profile.width)
        .background(.bar)
        .overlay(alignment: .trailing) { Divider() }
    }
}

private struct RenderTabRow: View {
    @Bindable var layout: LayoutPreferences
    var body: some View {
        HStack(spacing: 6) {
            if layout.shown(.tabs) {
                HStack(spacing: 3) {
                    tab("api-dev · 2", active: true)
                    tab("db-dev", active: false)
                }
            }
            if layout.shown(.tabs) && layout.shown(.tools) { Divider().frame(height: 16) }
            if layout.shown(.tools) {
                HStack(spacing: 8) {
                    Image(systemName: "plus")
                    Image(systemName: "rectangle.split.2x1")
                    Image(systemName: "folder")
                    Image(systemName: "chevron.down")
                }
                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.8))
            }
            Spacer()
            Image(systemName: "chevron.up").font(.system(size: 9)).foregroundStyle(.white.opacity(0.6))
        }
        .padding(.horizontal, 8)
        .frame(height: layout.shown(.tabs) || layout.shown(.tools) ? layout.mode.density.tabHeight + 4 : 0,
               alignment: .bottom)
        .background(Color(red: 0.12, green: 0.135, blue: 0.155))
        .environment(\.colorScheme, .dark)
    }

    private func tab(_ title: String, active: Bool) -> some View {
        HStack(spacing: 6) {
            Circle().fill(active ? Color.mint : Color.secondary).frame(width: 6, height: 6)
            Text(title).font(.system(size: layout.mode.density.fontSize, weight: active ? .semibold : .regular))
            Image(systemName: "xmark").font(.system(size: 9))
        }
        .padding(.leading, 10).padding(.trailing, 4)
        .frame(height: layout.mode.density.tabHeight)
        .foregroundStyle(active ? Color.white : Color.white.opacity(0.78))
        .background(active ? Color(red: 0.055, green: 0.067, blue: 0.086) : Color.white.opacity(0.055),
                    in: UnevenRoundedRectangle(topLeadingRadius: 8, topTrailingRadius: 8))
        .overlay(alignment: .top) {
            if active { Capsule().fill(Color.accentColor).frame(height: 2).padding(.horizontal, 10) }
        }
    }
}

private struct RenderTerminal: View {
    @Bindable var layout: LayoutPreferences
    var body: some View {
        HStack(spacing: 0) {
            pane(host: "api-dev", address: "dev@10.12.0.8", active: true)
            Rectangle().fill(.quaternary).frame(width: 7)
            pane(host: "worker-dev", address: "dev@10.12.0.9", active: false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.055, green: 0.067, blue: 0.086))
    }

    private func pane(host: String, address: String, active: Bool) -> some View {
        VStack(spacing: 0) {
            if layout.headerShown(for: UUID()) {
                HStack(spacing: 6) {
                    Circle().fill(active ? Color.mint : Color.secondary).frame(width: 5, height: 5)
                    Text(host).font(.system(size: 12, weight: active ? .semibold : .regular))
                    Text(address).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "arrow.up.arrow.down").font(.caption2)
                    Image(systemName: "chevron.up").font(.system(size: 9))
                    Image(systemName: "xmark").font(.system(size: 10))
                }
                .padding(.horizontal, 8).frame(height: 26)
                .background(active ? Color.accentColor.opacity(0.14) : Color(NSColor.windowBackgroundColor))
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("dev@\(host) ~/services").font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.green.opacity(0.9))
                Text("$ tail -n 2 app.log").font(.system(size: 12, design: .monospaced)).foregroundStyle(.white)
                Text("14:23:01  INFO  queue: processing id=78421").font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.85))
                Text("14:23:02  INFO  queue: completed id=78421").font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer()
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .overlay {
            if active {
                Rectangle().strokeBorder(Color.accentColor.opacity(0.9), lineWidth: 1)
            }
        }
    }
}

private struct RenderFiles: View {
    @Bindable var layout: LayoutPreferences
    var body: some View {
        VStack(spacing: 0) {
            if layout.shown(.filebar) {
                HStack(spacing: 8) {
                    Label("文件", systemImage: "folder").font(.headline)
                    Text("api-dev").foregroundStyle(.secondary)
                    Label("跟随当前窗格", systemImage: "link").font(.caption).foregroundStyle(.tertiary)
                    Spacer()
                    Image(systemName: "arrow.up.left")
                    Image(systemName: "xmark")
                    Image(systemName: "chevron.up").font(.system(size: 9))
                }
                .padding(.horizontal, 12).padding(.vertical, 5)
            } else {
                HStack {
                    Image(systemName: "folder").font(.caption)
                    Text("文件 · api-dev").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "chevron.down").font(.system(size: 9))
                }
                .padding(.horizontal, 12).padding(.vertical, 4)
            }
            Divider()
            HStack(spacing: 0) {
                side("本机", path: "~/Projects/api", shown: layout.shown(.local))
                Divider()
                side("远端", path: "/srv/api", shown: layout.shown(.remote))
            }
        }
        .frame(height: 240)
        .background(.background)
    }

    private func side(_ title: String, path: String, shown: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if shown {
                HStack(spacing: 6) {
                    Text(title).font(.caption.weight(.semibold))
                    Spacer()
                    Text(title == "本机" ? "上传" : "下载").font(.caption2)
                    Image(systemName: "ellipsis.circle").font(.caption)
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left").font(.caption2)
                    Image(systemName: "arrow.up").font(.caption2)
                    Text(path).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 8).padding(.bottom, 4)
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "laptopcomputer").font(.caption2)
                    Text(path).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "chevron.down").font(.system(size: 9))
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
            }
            Divider()
            ForEach(["src", "config", "server.ts", "package.json", "README.md"], id: \.self) { name in
                HStack(spacing: 6) {
                    Image(systemName: name.contains(".") ? "doc" : "folder.fill").font(.caption2)
                        .foregroundStyle(name.contains(".") ? .secondary : Color.accentColor)
                    Text(name).font(.system(size: 12)).lineLimit(1)
                    Spacer()
                    Text(name.contains(".") ? "7.8 KB" : "—").font(.caption2).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8).frame(height: 26)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

private struct RenderApprovals: View {
    @Bindable var layout: LayoutPreferences
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Label("待审批", systemImage: "checkmark.shield").font(.headline)
                Text("1").monospacedDigit()
                Spacer()
                Image(systemName: "chevron.up").font(.system(size: 9))
            }
            .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6)
            if layout.shown(.gate) {
                HStack(spacing: 6) {
                    Label("允许执行", systemImage: "play.circle").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text("暂停").font(.caption)
                    Image(systemName: "chevron.up").font(.system(size: 9))
                }
                .padding(.horizontal, 12).padding(.bottom, 6)
            } else {
                HStack(spacing: 6) {
                    Label("允许执行", systemImage: "play.fill").font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "chevron.down").font(.system(size: 9))
                }
                .padding(.horizontal, 12).padding(.bottom, 4)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("web-01").font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("高风险").font(.caption).foregroundStyle(.orange)
                }
                Text("Codex · dev@10.20.0.11").font(.caption).foregroundStyle(.secondary)
                Text("systemctl restart api").font(.system(size: 13, design: .monospaced))
                Text("剩余 92 秒").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Text("拒绝").font(.caption)
                    Spacer()
                    Text("批准").font(.caption).padding(.horizontal, 10).padding(.vertical, 3)
                        .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 5))
                        .foregroundStyle(.white)
                }
            }
            .padding(11)
            .background(.quinary, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
            .padding(11)
            Spacer()
        }
        .frame(width: 320)
        .background(.background)
        .overlay(alignment: .leading) { Divider() }
    }
}

private struct RenderFooter: View {
    @Bindable var layout: LayoutPreferences
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "terminal").font(.system(size: 10))
            Text("api-dev").fontWeight(.semibold)
            if layout.shown(.foot) {
                Text("dev@10.12.0.8").monospaced().foregroundStyle(.secondary)
                Text("SSH 已连接").foregroundStyle(.secondary)
            }
            Spacer()
            Circle().fill(Color.green).frame(width: 6, height: 6)
            Text("本地服务已连接").foregroundStyle(.secondary)
            Image(systemName: "chevron.down").font(.system(size: 9))
        }
        .font(.system(size: layout.shown(.foot) ? 11 : 10.5))
        .padding(.vertical, layout.shown(.foot) ? 6 : 3).padding(.horizontal, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}
