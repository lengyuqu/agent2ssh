import SwiftUI

/// A queued plan specifies both SSH endpoints. No file picker or Mac file URL
/// enters this form, even when it was opened from the terminal's file pane.
struct RemoteManagedTransferForm: View {
    let workspace: Workspace
    let source: ManagedFileBatchSource?
    let submit: (ManagedFileBatchPlan) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var revision: UUID?
    @State private var sourceHost = ""
    @State private var destinationHost = ""
    @State private var sourceDirectory = ""
    @State private var destinationDirectory = ""
    @State private var names = ""
    @State private var replace = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("跨主机复制")).font(.title2.bold())
            if let service = workspace.remoteServiceName {
                Text(L("远程服务 · \(service)")).foregroundStyle(.secondary)
            }
            hostPicker(L("源 SSH 主机"), selection: $sourceHost)
                .disabled(source != nil)
                .accessibilityIdentifier("remote-managed-source-host")
            TextField(L("源 SSH 目录"), text: $sourceDirectory)
                .disabled(source != nil)
                .accessibilityIdentifier("remote-managed-source-directory")
            hostPicker(L("目标 SSH 主机"), selection: $destinationHost)
                .accessibilityIdentifier("remote-managed-destination-host")
            TextField(L("目标 SSH 目录"), text: $destinationDirectory)
                .accessibilityIdentifier("remote-managed-destination-directory")
            Text(L("每行一个文件名"))
            TextEditor(text: $names).font(.body.monospaced()).frame(height: 96)
                .disabled(source != nil)
                .accessibilityIdentifier("remote-managed-file-names")
            Toggle(L("允许覆盖目标文件"), isOn: $replace)
                .accessibilityIdentifier("remote-managed-replace")
            if let error { Text(error).font(.caption).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("预览")) { preview() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!workspace.supportsShared("sftp.managed_exchange") || revision != workspace.hostRevision)
                    .accessibilityIdentifier("remote-managed-preview")
            }
        }
        .padding(18)
        .frame(width: 520)
        .onAppear {
            revision = source?.revision ?? workspace.hostRevision
            sourceHost = source?.endpoint.route?.host.name ?? workspace.selected ?? ""
            sourceDirectory = source?.directory ?? ""
            names = source?.entries.map(\.name).joined(separator: "\n") ?? ""
        }
    }

    private func hostPicker(_ title: String, selection: Binding<String>) -> some View {
        Picker(title, selection: selection) {
            Text(L("请选择")).tag("")
            ForEach(workspace.hosts, id: \.name) { host in
                Text(host.name + " · " + host.address).tag(host.name)
            }
        }
    }

    private func preview() {
        let files = source?.entries.map(\.name) ?? names.split(whereSeparator: \.isNewline).map(String.init)
        guard let revision, revision == workspace.hostRevision, sourceHost != destinationHost,
              let origin = workspace.sharedHostRoute(sourceHost),
              let destination = workspace.sharedHostRoute(destinationHost),
              source?.endpoint.route.map(RemoteEditorRoutePayload.init) == nil ||
                  source?.endpoint.route.map(RemoteEditorRoutePayload.init) == RemoteEditorRoutePayload(route: origin),
              validDirectory(sourceDirectory), validDirectory(destinationDirectory),
              (1...32).contains(files.count), Set(files.map { Data($0.utf8) }).count == files.count,
              files.allSatisfy({ FilePath.validName($0) && FilePath.shellQuoted("/" + $0) != nil }) else {
            error = L("请选择不同的 SSH 主机、绝对目录和最多 32 个普通文件名。")
            return
        }
        let routes = [origin, destination].map(RemoteEditorRoutePayload.init)
        let units = files.map { name in
            let request = ManagedTransferRequest(
                host: origin.host.name, operation: "exchange", path: FilePath.join(sourceDirectory, name),
                localPath: nil, transferId: UUID(), replace: replace,
                destinationHost: destination.host.name, destinationPath: FilePath.join(destinationDirectory, name),
                expectedRoutes: routes)
            return ManagedFileUnit(request: request, relativePath: name,
                                   size: source?.entries.first { $0.name == name }?.size)
        }
        submit(.init(source: .remote(origin), sourceDirectory: sourceDirectory, destination: .remote(destination),
                     destinationDirectory: destinationDirectory, revision: revision, directories: [], files: units))
    }

    private func validDirectory(_ path: String) -> Bool {
        guard FilePath.shellQuoted(path) != nil else { return false }
        return path == "/" || path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            .allSatisfy { FilePath.validName(String($0)) }
    }
}
