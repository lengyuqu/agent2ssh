import SwiftUI

struct WorkbenchRail: View {
    @Environment(\.openSettings) private var openSettings
    @Binding var page: ConsolePage
    let mode: LayoutMode
    var credentialsWaiting: Int = 0
    // A registered service has its own management routes and capability set.
    // The settings button must never silently fall back to local preferences.
    var registered: Workspace? = nil
    var managementSelected = false
    var openManagement: (() -> Void)? = nil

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
                        if available(destination) {
                            pageButton(destination)
                        }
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
        guard managementSelected || page != destination || destination == .terminal else { return }
        page = destination
    }

    private func available(_ destination: ConsolePage) -> Bool {
        guard let registered else { return true }
        switch destination {
        case .terminal, .activity: return true
        case .credentials: return RemoteManagementDestination.settings(.credentials).isAvailable(in: registered)
        case .audit: return NavigationModule.audit.isAvailable(in: registered)
        }
    }

    private func pageButton(_ destination: ConsolePage) -> some View {
        let selected = !managementSelected && page == destination
        let waiting = destination == .credentials ? credentialsWaiting : 0
        let status = waiting > 0 ? L("\(waiting) 个待应答提示") : ""

        return Button {
            navigate(to: destination)
        } label: {
            railLabel(destination.title, icon: destination.icon, selected: selected, badged: waiting > 0)
                .overlay(alignment: .topTrailing) {
                    if let badge = ChromeMetrics.displayedCount(waiting) {
                        waitingBadge(badge)
                    }
                }
        }
        .buttonStyle(ChromeButtonStyle(selected: selected, cornerRadius: 8))
        .help(status.isEmpty ? destination.title : "\(destination.title) · \(status)")
        .accessibilityLabel(destination.title)
        .accessibilityValue(status)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(registered == nil ? "page-\(destination.id)" : "remote-workflow-\(destination.id)")
    }

    @ViewBuilder private var settingsButton: some View {
        if let registered {
            let enabled = RemoteManagementDestination.hosts.isAvailable(in: registered)
            Button { openManagement?() } label: { railLabel(L("管理"), icon: "gearshape", selected: managementSelected) }
                .buttonStyle(ChromeButtonStyle(selected: managementSelected, cornerRadius: 8))
                .disabled(!enabled)
                .accessibilityAddTraits(managementSelected ? .isSelected : [])
                .help(enabled ? L("管理") : registered.remoteManagementUnavailableMessage)
                .accessibilityLabel(enabled ? L("管理") : L("远程管理不可用"))
                .accessibilityIdentifier(enabled ? "remote-workflow-management" : "remote-workflow-management-unavailable")
        } else {
            Button { openSettings() } label: { railLabel(L("设置"), icon: "gearshape") }
                .buttonStyle(ChromeButtonStyle(cornerRadius: 8))
                .help(L("打开设置  ⌘,"))
                .accessibilityLabel(L("设置"))
                .accessibilityIdentifier("open-settings")
        }
    }

    private func railLabel(_ title: String, icon: String, selected: Bool = false, badged: Bool = false) -> some View {
        let compactBadge = badged && mode.density == .compact
        return VStack(spacing: 2) {
            ChromeSymbol(name: icon, size: 15, weight: selected ? .semibold : .medium)
                .offset(x: compactBadge ? -3 : 0, y: compactBadge ? 3 : 0)
            if mode == .standard {
                Text(title)
                    .font(.system(size: 9, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
        }
        .padding(.horizontal, 2)
        .foregroundStyle(selected ? .primary : .secondary)
        .frame(width: max(0, Self.width(for: mode) - 8), height: mode == .standard ? 42 : 36)
        .overlay(alignment: .leading) {
            if selected {
                Capsule()
                    .fill(NativeAppColors.accent)
                    .frame(width: 2, height: 14)
                    .offset(x: 3)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
        }
    }

    private func waitingBadge(_ count: String) -> some View {
        Text(verbatim: count)
            .font(.system(size: 8, weight: .semibold).monospacedDigit())
            .foregroundStyle(.primary)
            .padding(.horizontal, 3)
            .frame(minWidth: 13, minHeight: 13)
            .background(.regularMaterial, in: Capsule())
            .overlay { Capsule().strokeBorder(.primary.opacity(0.24)) }
            .padding(2)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
    }
}
