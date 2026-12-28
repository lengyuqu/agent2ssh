import SwiftUI

struct WorkbenchRail: View {
    @Environment(\.openSettings) private var openSettings
    @Binding var page: ConsolePage
    let mode: LayoutMode
    var credentialsWaiting: Int = 0

    nonisolated static func width(for mode: LayoutMode) -> CGFloat {
        switch mode {
        case .standard: 56
        case .compact: 44
        case .focus: 0
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(ConsolePage.allCases) { destination in
                        pageButton(destination)
                    }
                }
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)

            settingsButton
                .padding(.vertical, 6)
        }
        .frame(width: Self.width(for: mode))
        .frame(maxHeight: .infinity)
        .background(NativeAppColors.chrome)
        .overlay(alignment: .trailing) { Divider().allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workbench-rail")
    }

    func navigate(to destination: ConsolePage) {
        // The window's terminal route also gives focus back to the active pane.
        // Re-selecting another module must leave its current subpage alone.
        guard page != destination || destination == .terminal else { return }
        page = destination
    }

    private func pageButton(_ destination: ConsolePage) -> some View {
        let selected = page == destination
        let waiting = destination == .credentials ? credentialsWaiting : 0
        let status = waiting > 0 ? L("\(waiting) 个待应答提示") : ""

        return Button {
            navigate(to: destination)
        } label: {
            railLabel(destination.title, icon: destination.icon, selected: selected)
                .overlay(alignment: .topTrailing) {
                    if waiting > 0 {
                        waitingBadge(waiting)
                    }
                }
        }
        .buttonStyle(.borderless)
        .help(status.isEmpty ? destination.title : "\(destination.title) · \(status)")
        .accessibilityLabel(destination.title)
        .accessibilityValue(status)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("page-\(destination.id)")
    }

    private var settingsButton: some View {
        Button {
            openSettings()
        } label: {
            railLabel(L("设置"), icon: "gearshape")
        }
        .buttonStyle(.borderless)
        .help(L("打开设置  ⌘,"))
        .accessibilityLabel(L("设置"))
        .accessibilityIdentifier("open-settings")
    }

    private func railLabel(_ title: String, icon: String, selected: Bool = false) -> some View {
        VStack(spacing: 2) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: selected ? .semibold : .medium))
            if mode == .standard {
                Text(title)
                    .font(.system(size: 9, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
        }
        .padding(.horizontal, 2)
        .foregroundStyle(selected ? .primary : .secondary)
        .frame(width: Self.width(for: mode) - 8, height: mode == .standard ? 42 : 36)
        .background {
            if selected {
                RoundedRectangle(cornerRadius: 7)
                    .fill(NativeAppColors.selected(fallback: .accentColor.opacity(0.16)))
            }
        }
        .contentShape(Rectangle())
    }

    private func waitingBadge(_ count: Int) -> some View {
        Text(verbatim: count > 99 ? "99+" : count.formatted())
            .font(.system(size: 8, weight: .semibold).monospacedDigit())
            .foregroundStyle(.primary)
            .padding(.horizontal, 3)
            .frame(minWidth: 13, minHeight: 13)
            .background(.regularMaterial, in: Capsule())
            .overlay { Capsule().strokeBorder(.primary.opacity(0.24)) }
            .offset(x: 2, y: -2)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
    }
}
