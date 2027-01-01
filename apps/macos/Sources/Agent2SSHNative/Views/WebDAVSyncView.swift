import SwiftUI

struct WebDAVSyncView: View {
    let workspace: Workspace
    var body: some View {
        if workspace.webdav.dataset.supported {
            WebDavDatasetView(workspace: workspace)
        } else {
            Text(L("当前服务不提供此模块"))
        }
    }
}

struct NoticeLineView: View {
    let text: String?
    let error: Bool
    let identifier: String

    var body: some View {
        if let text, !text.isEmpty {
            Text(text)
                .font(.caption)
                .foregroundStyle(error ? Color.red : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityIdentifier(identifier)
        }
    }
}
