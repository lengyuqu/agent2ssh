import SwiftUI

/// Actions for the main welcome area after the service reports zero hosts.
struct HostOnboardingCard: View {
    @Environment(\.openWindow) private var openWindow
    let workspace: Workspace
    let presentation: WelcomeStatePresentation
    @Binding var action: HostAction?

    var body: some View {
        VStack(spacing: 10) {
            if presentation.showsCreate {
                Button(L("新增主机"), systemImage: "plus") { action = .create }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("welcome-create")
            } else if presentation.showsImport {
                importSSH.buttonStyle(.borderedProminent)
            } else if workspace.canImportNetcatty {
                importNetcatty.buttonStyle(.borderedProminent)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { secondaryImports }
                VStack(spacing: 6) { secondaryImports }
            }
            .buttonStyle(.link)
            .font(.callout)

            if workspace.remoteServiceName == nil {
                Button(L("首次使用向导…")) { openWindow(id: FirstRunWizard.windowID) }
                    .buttonStyle(.link)
                    .font(.callout)
                    .accessibilityIdentifier("onboarding-open-wizard")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("onboarding-card")
    }

    @ViewBuilder private var secondaryImports: some View {
        if presentation.showsCreate && presentation.showsImport { importSSH }
        if workspace.canImportNetcatty && (presentation.showsCreate || presentation.showsImport) { importNetcatty }
    }

    private var importSSH: some View {
        Button(L("导入 SSH 配置")) { action = .importConfig }
            .accessibilityIdentifier("welcome-import")
    }

    private var importNetcatty: some View {
        Button(L("导入 Netcatty 备份")) { action = .importNetcatty }
            .accessibilityIdentifier("welcome-import-netcatty")
    }
}
