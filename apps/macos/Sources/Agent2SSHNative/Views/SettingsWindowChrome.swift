import AppKit
import SwiftUI

extension EnvironmentValues {
    // The same snippet and connection views also appear outside Settings.
    @Entry var settingsToolbarSection: SettingsSection? = nil
}

/// Settings scenes default to AppKit's expanded preferences toolbar. Keep
/// SwiftUI's split-view toggle and native title bar, but use one compact row.
struct SettingsWindowChrome: NSViewRepresentable {
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {}

    final class Anchor: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.didUpdateNotification, object: nil)
            guard let window else { return }
            // SwiftUI also resets the Settings style mask when restoring the
            // saved frame. A queued one-shot update races that layout pass.
            center.addObserver(self, selector: #selector(applyChrome),
                               name: NSWindow.didUpdateNotification, object: window)
            DispatchQueue.main.async { [weak self] in self?.applyChrome() }
        }

        @objc private func applyChrome() {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            if window.toolbarStyle != .unifiedCompact { window.toolbarStyle = .unifiedCompact }
            if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
            let controls: NSWindow.StyleMask = [.miniaturizable, .resizable]
            if !window.styleMask.contains(controls) { window.styleMask.formUnion(controls) }
        }
    }
}

struct SettingsWindowToolbar: ToolbarContent {
    let workspace: Workspace

    private var heading: some View {
        let title = SettingsView.meta(for: workspace.settingsSection).title
        return HStack(spacing: 6) {
            Text(title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("settings-section-title")
                // Toolbar hosting views can cache an old accessibility label
                // even after the displayed language has changed.
                .id(title)
            if workspace.settingsSection == .snippets {
                Text(workspace.snippets.snippets.count.formatted())
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .padding(.leading, 16)
    }

    var body: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .navigation) { heading }
                .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.flexible, placement: .primaryAction)
            if workspace.settingsSection == .appearance {
                ToolbarItem(placement: .primaryAction) { AppearanceSaveStatus() }
                    .sharedBackgroundVisibility(.hidden)
            }
        } else {
            ToolbarItem(placement: .navigation) { heading }
            if workspace.settingsSection == .appearance {
                ToolbarItem(placement: .primaryAction) { AppearanceSaveStatus() }
            }
        }
    }
}

private struct AppearanceSaveStatus: View {
    private var state: AppearancePersistenceState { AppearancePreferences.shared.state }

    private var status: (text: String, icon: String) {
        switch state {
        case .saved: (L("已保存"), "checkmark.circle")
        case .sessionOnly: (L("仅本次有效：无法写入外观偏好"), "exclamationmark.triangle")
        case .recovered: (L("外观偏好已损坏，已恢复默认值"), "arrow.counterclockwise.circle")
        }
    }

    var body: some View {
        let current = status
        return Label(current.text, systemImage: current.icon)
            .labelStyle(.titleAndIcon)
            .font(.caption)
            .foregroundStyle(state == .saved ? Color.secondary : Color.orange)
            .lineLimit(1)
            .help(state == .saved ? L("外观偏好已保存") : current.text)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(current.text)
            .accessibilityIdentifier("appearance-state")
            .id(current.text)
            .padding(.trailing, 14)
    }
}
