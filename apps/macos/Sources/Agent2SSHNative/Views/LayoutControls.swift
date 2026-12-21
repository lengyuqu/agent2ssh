import SwiftUI

/// The small chevron a region uses to fold itself. The label is always
/// "收起／展开 + 区域名" so VoiceOver never has to guess the scope.
struct RegionFoldButton: View {
    let region: LayoutRegion
    let shown: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: shown ? "chevron.up" : "chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help("\(shown ? L("收起") : L("展开"))\(region.title)")
        .accessibilityLabel("\(shown ? L("收起") : L("展开"))\(region.title)")
        .accessibilityIdentifier("fold-\(region.rawValue)")
    }
}

/// A labelled horizontal strip: the heading plus the region's own controls and
/// its fold chevron. Used by the tab bar, the terminal tools, the file bar and
/// the management toolbars so every fold looks and reads the same.
struct RegionStrip<Content: View>: View {
    let region: LayoutRegion
    let layout: LayoutPreferences
    var density: LayoutDensity = .regular
    @ViewBuilder var content: Content

    var body: some View {
        let shown = layout.shown(region)
        HStack(spacing: 8) {
            if shown { content } else { Spacer(minLength: 0) }
            if shown {
                RegionFoldButton(region: region, shown: true) { layout.set(region, shown: false) }
            }
        }
        .frame(height: density.stripHeight)
        .padding(.horizontal, 10)
    }
}

enum LayoutDensity {
    case regular, compact

    var stripHeight: CGFloat { self == .compact ? 28 : 34 }
    var rowHeight: CGFloat { self == .compact ? 27 : 34 }
    var tabHeight: CGFloat { self == .compact ? 30 : 36 }
    var titleHeight: CGFloat { self == .compact ? 24 : 28 }
    var fontSize: CGFloat { self == .compact ? 12 : 13 }
    var controlSize: ControlSize { self == .compact ? .small : .regular }
}

extension LayoutMode {
    var density: LayoutDensity { self == .compact ? .compact : .regular }
}
