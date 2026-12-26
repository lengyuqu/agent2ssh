import SwiftUI

/// First-use card shown in the host sidebar only after a successful host read
/// returned an empty list.
///
/// It is never shown while the daemon is offline, while the first host read is
/// still in flight, or after a failed read — those states each have their own
/// explanation in the sidebar.
struct HostOnboardingCard: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Bindable var workspace: Workspace
    @Binding var action: HostAction?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(L("开始使用 Agent2SSH"), systemImage: "sparkles")
                .font(.callout.weight(.semibold))
            Text(L("配置一台主机后即可打开终端、管理文件和运行剧本。也可以先导入已有配置或生成 SSH 密钥。"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 5) {
                Button {
                    openWindow(id: FirstRunWizard.windowID)
                } label: {
                    Label(L("首次使用向导…"), systemImage: "map")
                }
                .accessibilityIdentifier("onboarding-open-wizard")

                Button {
                    action = .create
                } label: {
                    Label(L("新增主机"), systemImage: "plus.circle")
                }
                .disabled(!workspace.canWriteHosts)
                .help(workspace.canWriteHosts ? L("在主机栏新增一台 SSH 主机") : L("当前 daemon 不支持写入主机；更新 daemon 后可用"))
                .accessibilityIdentifier("onboarding-add-host")

                if workspace.canImportHosts {
                    Button {
                        action = .importConfig
                    } label: {
                        Label(L("导入 SSH 配置"), systemImage: "square.and.arrow.down")
                    }
                    .accessibilityIdentifier("onboarding-import-ssh")
                }
                if workspace.canImportNetcatty {
                    Button {
                        action = .importNetcatty
                    } label: {
                        Label(L("导入 Netcatty 备份"), systemImage: "square.and.arrow.down")
                    }
                    .accessibilityIdentifier("onboarding-import-netcatty")
                }

                Button {
                    workspace.settingsSection = .keys
                    openSettings()
                } label: {
                    Label(L("生成密钥"), systemImage: "key")
                }
                .disabled(!workspace.canManageKeys)
                .help(workspace.canManageKeys ? L("打开设置中的 SSH 密钥页生成受管密钥") : L("当前 daemon 不支持受管密钥；请在较新版本中生成密钥"))
                .accessibilityIdentifier("onboarding-generate-key")

                Button {
                    workspace.settingsSection = .diagnostics
                    openSettings()
                } label: {
                    Label(L("打开设置"), systemImage: "gearshape")
                }
                .accessibilityIdentifier("onboarding-open-settings")
            }
            .buttonStyle(.link)
            .font(.caption)
            if !workspace.canWriteHosts && !workspace.canImportHosts && !workspace.canImportNetcatty {
                Text(L("当前 daemon 缺少主机写入与导入能力；更新 daemon 后可从主机栏新增或导入主机。"))
                    .font(.caption2).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("onboarding-capability-note")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("onboarding-card")
    }
}
