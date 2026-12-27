import SwiftUI

struct CrossHostCopyView: View {
    let workspace: Workspace
    let source: ManagedFileBatchSource
    let close: () -> Void
    @State private var host = ""
    @State private var route: SharedHostRoute?
    @State private var path = "."
    @State private var listing: FileListing?
    @State private var busy = false
    @State private var error: String?
    @State private var plan: ManagedFileBatchPlan?

    var body: some View {
        if let plan {
            ManagedTransfersView(workspace: workspace, batchSubmission: plan)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text(L("SSH 文件复制")).font(.title2.bold())
                Text(source.endpoint.title + " · " + source.directory)
                    .font(.caption.monospaced()).textSelection(.enabled)
                Text(L("已选 \\(source.entries.count) 项")).font(.caption).foregroundStyle(.secondary)
                hostPicker
                directoryToolbar
                directoryListing
                if let error { Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled) }
                HStack {
                    if busy { ProgressView().controlSize(.small) }
                    Spacer()
                    Button(L("取消"), action: close)
                    Button(L("预览")) { prepare() }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy || route == nil || listing?.path != path ||
                            !workspace.available || source.revision != workspace.hostRevision)
                        .accessibilityIdentifier("exchange-preview")
                }
            }
            .padding(16)
        }
    }

    private var targets: [Host] {
        let sourceHost = source.endpoint.route?.host.name
        return workspace.hosts.filter {
            $0.name != sourceHost || workspace.supportsShared(ManagedFileCopyLocation.sameHostCapability)
        }
    }

    private var hostPicker: some View {
        Picker(L("目标主机"), selection: $host) {
            Text(L("请选择")).tag("")
            ForEach(targets) { target in
                Text(target.name + " · " + target.address).tag(target.name)
            }
        }
        .disabled(busy)
        .onChange(of: host) { _, new in
            route = workspace.sharedHostRoute(new)
            listing = nil
            path = "."
            if route != nil { load() }
        }
        .accessibilityIdentifier("exchange-destination-host")
    }

    private var directoryToolbar: some View {
        HStack {
            TextField(L("目标目录"), text: $path)
                .textFieldStyle(.roundedBorder)
                .disabled(busy)
                .onSubmit { load() }
                .accessibilityIdentifier("exchange-destination-path")
            Button(L("上一级")) {
                path = FilePath.parent(listing?.path ?? "/")
                load()
            }.disabled(busy || listing == nil || listing?.path == "/")
            Button(L("前往目录")) { load() }.disabled(busy || route == nil)
                .accessibilityIdentifier("exchange-destination-load")
        }
    }

    @ViewBuilder private var directoryListing: some View {
        if let listing {
            let directories = listing.entries.filter { $0.isDirectory }
            List(directories) { entry in
                Button {
                    path = FilePath.join(listing.path, entry.name)
                    load()
                } label: { Label(entry.name, systemImage: "folder") }
                .buttonStyle(.plain)
                .disabled(busy)
            }.frame(minHeight: 140)
        } else { Spacer() }
    }

    private func load() {
        guard !busy, let route, source.revision == workspace.hostRevision else { return }
        let requested = path
        busy = true
        listing = nil
        error = nil
        Task {
            defer { busy = false }
            do {
                try await workspace.verifySharedHostRoutes([route], revision: source.revision)
                let value = try await ManagedFilePlanner.list(workspace: workspace, endpoint: .remote(route),
                    path: requested, revision: source.revision, resolve: true)
                guard source.revision == workspace.hostRevision else { return }
                path = value.path
                listing = value
            } catch { self.error = error.localizedDescription }
        }
    }

    private func prepare() {
        guard !busy, let route, let listing, listing.path == path,
              source.revision == workspace.hostRevision else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                plan = try await ManagedFilePlanner.build(workspace: workspace, source: source,
                    destination: .remote(route), destinationPath: listing.path)
            } catch { self.error = error.localizedDescription }
        }
    }
}
