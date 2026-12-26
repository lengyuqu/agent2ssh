import SwiftUI

/// An operation can be waiting while its own sheet is on screen.
struct RemoteApprovalLink: View {
    let workspace: Workspace
    @State private var presented = false

    var body: some View {
        Button(workspace.approvals.isEmpty ? L("审批") : L("待审批 \(workspace.approvals.count)")) {
            workspace.refreshApprovals()
            presented = true
        }
        .disabled(!workspace.available || (workspace.remoteServiceName != nil && !workspace.remoteOperationsSupported))
        .accessibilityIdentifier("remote-workflow-modal-approvals")
        .sheet(isPresented: $presented) {
            VStack(spacing: 5) {
                if let service = workspace.remoteServiceName {
                    Text(L("远程服务 · \(service)")).font(.headline).padding(.top, 12)
                }
                ApprovalPanel(workspace: workspace, onFold: { presented = false })
                Button(L("关闭")) { presented = false }
                    .keyboardShortcut(.cancelAction).padding(.bottom, 10)
            }
            .frame(minWidth: 420, idealWidth: 480, minHeight: 370, idealHeight: 490)
        }
    }
}
