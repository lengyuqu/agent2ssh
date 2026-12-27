import SwiftUI

struct RemoteCredentialView: View {
    let workspace: Workspace

    var body: some View {
        Group {
            if let context = workspace.remoteCredentialContext {
                CredentialsView(workspace: workspace, remoteContext: context)
                    .task { await workspace.credentials.pollPrompts() }
                    .id(context)
            } else {
                Label(L("登记服务的凭据管理暂不可用。"), systemImage: "info.circle")
                    .foregroundStyle(.secondary)
                    .padding(18)
                    .accessibilityIdentifier("remote-credentials-unavailable")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-credentials")
    }
}
