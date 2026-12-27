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
    @State private var error: String?
    @State private var preparing: Task<Void, Never>?

    private var supportsTree: Bool { workspace.supportsShared(ManagedFilePlanner.remoteTreeCapability) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("SSH 文件复制")).font(.title2.bold())
            if let service = workspace.remoteServiceName {
                Text(L("远程服务 · \(service)")).foregroundStyle(.secondary)
            }
            hostPicker(L("源 SSH 主机"), selection: $sourceHost)
                .disabled(source != nil || preparing != nil)
                .accessibilityIdentifier("remote-managed-source-host")
            TextField(L("源 SSH 目录"), text: $sourceDirectory)
                .disabled(source != nil || preparing != nil)
                .accessibilityIdentifier("remote-managed-source-directory")
            hostPicker(L("目标 SSH 主机"), selection: $destinationHost)
                .disabled(preparing != nil)
                .accessibilityIdentifier("remote-managed-destination-host")
            TextField(L("目标 SSH 目录"), text: $destinationDirectory)
                .disabled(preparing != nil)
                .accessibilityIdentifier("remote-managed-destination-directory")
            Text(supportsTree ? L("每行一个文件或目录名") : L("每行一个文件名"))
            TextEditor(text: $names).font(.body.monospaced()).frame(height: 96)
                .disabled(source != nil || preparing != nil)
                .accessibilityIdentifier("remote-managed-file-names")
            if !workspace.supportsShared("sftp.managed_batch_preview") {
                Text(L("此服务仅支持无覆盖复制。更新服务后可在预览中选择覆盖。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("remote-managed-compatibility")
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("remote-managed-error")
            }
            HStack {
                Spacer()
                if preparing != nil { ProgressView().controlSize(.small) }
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("预览")) { preview() }
                    .buttonStyle(.borderedProminent)
                    .disabled(preparing != nil || !workspace.supportsShared("sftp.managed_exchange") ||
                        revision != workspace.hostRevision)
                    .accessibilityIdentifier("remote-managed-preview")
            }
        }
        .padding(18)
        .frame(width: 520)
        .onDisappear { preparing?.cancel() }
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
        let enabled = supportsTree
        let countLimit = enabled ? 10_000 : 32
        guard let revision, revision == workspace.hostRevision,
              let origin = workspace.sharedHostRoute(sourceHost),
              let destination = workspace.sharedHostRoute(destinationHost),
              source?.endpoint.route.map(RemoteEditorRoutePayload.init) == nil ||
                  source?.endpoint.route.map(RemoteEditorRoutePayload.init) == RemoteEditorRoutePayload(route: origin),
              validDirectory(sourceDirectory), validDirectory(destinationDirectory),
              (1...countLimit).contains(files.count), Set(files.map { Data($0.utf8) }).count == files.count,
              files.allSatisfy({ FilePath.validName($0) && FilePath.shellQuoted("/" + $0) != nil }) else {
            error = enabled ? L("请选择 SSH 主机、绝对目录和有效的文件或目录名。") :
                L("请选择 SSH 主机、绝对目录和最多 32 个普通文件名。")
            return
        }
        error = nil
        if enabled {
            previewTree(names: files, origin: origin, destination: destination, revision: revision)
            return
        }
        guard source?.entries.allSatisfy({ $0.kind == .regular }) != false else {
            error = L("请选择 SSH 主机、绝对目录和最多 32 个普通文件名。")
            return
        }
        guard sourceHost != destinationHost else {
            error = L("请更新所选服务以支持同主机复制。")
            return
        }
        let routes = [origin, destination].map(RemoteEditorRoutePayload.init)
        let units = files.map { name in
            let request = ManagedTransferRequest(
                host: origin.host.name, operation: "exchange", path: FilePath.join(sourceDirectory, name),
                localPath: nil, transferId: UUID(), replace: false,
                destinationHost: destination.host.name, destinationPath: FilePath.join(destinationDirectory, name),
                expectedRoutes: routes)
            return ManagedFileUnit(request: request, relativePath: name,
                                   size: source?.entries.first { $0.name == name }?.size)
        }
        submit(.init(source: .remote(origin), sourceDirectory: sourceDirectory, destination: .remote(destination),
                     destinationDirectory: destinationDirectory, revision: revision, directories: [], files: units))
    }

    private func previewTree(names: [String], origin: SharedHostRoute, destination: SharedHostRoute, revision: UUID) {
        let from = sourceDirectory
        let to = destinationDirectory
        preparing = Task {
            defer { preparing = nil }
            do {
                let selection: ManagedFileBatchSource
                if let source {
                    selection = source
                } else {
                    let listing = try await ManagedFilePlanner.list(workspace: workspace, endpoint: .remote(origin),
                        path: from, revision: revision, resolve: true)
                    let entriesByName = Dictionary(uniqueKeysWithValues: listing.entries.map { ($0.id, $0) })
                    let chosen = try names.map { name in
                        guard let entry = entriesByName[Data(name.utf8)] else {
                            throw DaemonError(message: L("源目录中找不到「\(name)」。"))
                        }
                        return entry
                    }
                    selection = ManagedFileBatchSource(endpoint: .remote(origin), directory: listing.path,
                                                       entries: chosen, revision: revision)
                }
                let plan = try await ManagedFilePlanner.build(workspace: workspace, source: selection,
                    destination: .remote(destination), destinationPath: to)
                try Task.checkCancellation()
                submit(plan)
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func validDirectory(_ path: String) -> Bool {
        guard FilePath.shellQuoted(path) != nil else { return false }
        return path == "/" || path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            .allSatisfy { FilePath.validName(String($0)) }
    }
}
