import SwiftUI

struct RemoteTeamConfigView: View {
    let workspace: Workspace
    let templates: Bool

    var body: some View {
        if let target = workspace.registeredTeamConfigTarget, let service = target.service {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("所选远程服务：\(service)"))
                        .font(.callout.weight(.medium))
                        .accessibilityIdentifier("remote-team-config-target")
                    if !templates {
                        Text(L("在此 Mac 选择或保存文件。导入会更新所选登记服务的配置。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                Divider()
                if templates {
                    TemplateSectionView(store: workspace.configSync, onSelectedService: true)
                        .task(id: target.revision) { await workspace.configSync.loadTemplates() }
                } else {
                    TransportSectionView(store: workspace.configSync, workspace: workspace)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(templates ? "remote-config-templates" : "remote-team-config")
            .modifier(ConfigSyncConfirmationView(workspace: workspace))
        }
    }
}
