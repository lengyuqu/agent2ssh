import SwiftUI
import UniformTypeIdentifiers

struct ManagedKeysView: View {
    let workspace: Workspace
    var choose: ((ManagedKey) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var keys: [ManagedKey] = []
    @State private var defaultAlgorithm: KeyAlgorithm?
    @State private var draft: Draft?
    @State private var pickingFile = false
    @State private var busy = false
    @State private var loaded = false
    @State private var message: String?
    @State private var selectedKey: String?
    @State private var deleting: ManagedKey?

    private struct Draft {
        var name = ""
        var comment = ""
        var algorithm: KeyAlgorithm?
        var source: URL?
        var peerPath: String?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("受管 SSH 密钥")).font(.headline)
                Spacer()
                Button(L("刷新"), systemImage: "arrow.clockwise") {
                    Task { await load(revision: workspace.hostRevision) }
                }
                .disabled(busy || !workspace.canManageKeys)
                .accessibilityIdentifier("keys-refresh")
                if choose != nil || workspace.remoteServiceName != nil {
                    Button(L("关闭")) { dismiss() }.keyboardShortcut(.cancelAction)
                        .disabled(busy).accessibilityIdentifier("keys-close")
                }
            }
            if let service = workspace.remoteServiceName {
                Label(L("远程服务 · \(service)"), systemImage: "server.rack")
                Text(L("生成、复制和删除在所选服务上进行。只返回密钥信息和公钥。")).font(.caption)
            }
            if let message { Text(message).font(.callout).accessibilityIdentifier("keys-message") }
            if workspace.canManageKeys {
                HStack {
                    Button(L("生成密钥")) { draft = Draft(); message = nil }
                        .accessibilityIdentifier("keys-generate")
                    Button(L("复制私钥文件…")) {
                        if workspace.remoteServiceName == nil { pickingFile = true }
                        else { draft = Draft(peerPath: "") }
                        message = nil
                    }
                        .accessibilityIdentifier("keys-import")
                    Spacer()
                    if let defaultAlgorithm {
                        Text(L("生成默认值：\(defaultAlgorithm.label)")).font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("keys-default")
                    }
                }
                .disabled(busy || !loaded)
                if draft != nil { editor }
                if keys.isEmpty, loaded {
                    Text(L("没有受管密钥。")).foregroundStyle(.secondary)
                        .accessibilityIdentifier("keys-empty")
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(keys) { key in keyRow(key) }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            if busy { ProgressView().controlSize(.small) }
        }
        .padding(18)
        .frame(minWidth: 510, minHeight: 285, alignment: .topLeading)
        .task(id: workspace.canManageKeys ? workspace.hostRevision : nil) {
            let revision = workspace.hostRevision
            guard workspace.canManageKeys else {
                keys = []
                defaultAlgorithm = nil
                loaded = false
                return
            }
            draft = nil
            selectedKey = nil
            message = nil
            await load(revision: revision)
        }
        .fileImporter(isPresented: $pickingFile, allowedContentTypes: [.data]) { result in
            if case let .success(url) = result {
                draft = Draft(name: url.lastPathComponent, source: url)
            }
        }
        .fileDialogDefaultDirectory(DaemonSettings.sshDirectory)
        .interactiveDismissDisabled(busy)
        .sheet(item: $deleting) { key in
            VStack(alignment: .leading, spacing: 12) {
                Text(L("删除受管密钥「\(key.name)」？")).font(.headline)
                Text(key.privatePath).font(.caption.monospaced()).textSelection(.enabled)
                Text(L("这会删除受管私钥及同名公钥。通过复制导入的源文件保留。"))
                HStack {
                    Spacer()
                    Button(L("取消")) { deleting = nil }.keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("key-cancel-delete")
                    Button(L("删除"), role: .destructive) { deleting = nil; delete(key) }
                        .accessibilityIdentifier("key-confirm-delete")
                }
            }
            .padding(18)
            .frame(width: 430)
        }
    }

    private func keyRow(_ key: ManagedKey) -> some View {
        let references = referencedHosts(for: key)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button {
                    selectedKey = selectedKey == key.id ? nil : key.id
                } label: {
                    Label(key.name, systemImage: selectedKey == key.id ? "chevron.down" : "chevron.right")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("key-details-\(key.id)")
                Text(key.algorithmLabel).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let choose {
                    Button(L("使用此密钥")) { choose(key); dismiss() }
                        .disabled(busy)
                        .accessibilityIdentifier("key-use-\(key.id)")
                } else if workspace.canDeleteKeys {
                    Button(L("删除…")) { prepareDeletion(key) }
                        .disabled(busy || !loaded || !references.isEmpty)
                        .help(references.isEmpty ? L("删除受管副本") : L("请先修改引用此密钥的主机"))
                        .accessibilityIdentifier("key-delete-\(key.id)")
                }
            }
            if choose == nil {
                HostReferenceList(workspace: workspace, aliases: references, source: .key(key),
                                  identifier: "key-locate-host-\(key.id)") {
                    if workspace.remoteServiceName != nil { dismiss() }
                }
                .disabled(busy || !loaded)
            } else {
                let names = HostReferenceList.ordered(references)
                Text(names.isEmpty ? L("暂无主机引用") : L("主机：\(names.joined(separator: L("、")))"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if selectedKey == key.id {
                Text(key.privatePath).font(.caption.monospaced()).textSelection(.enabled)
                if key.publicKey.isEmpty {
                    Text(L("缺少可显示的公钥。")).font(.callout).foregroundStyle(.secondary)
                } else {
                    Text(key.publicKey).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            Divider()
        }
    }

    private func referencedHosts(for key: ManagedKey) -> [String] {
        let remote = workspace.remoteServiceName != nil
        return workspace.hosts.compactMap { host in
            HostReferenceSource.keyMatches(key, path: host.keyPath, remote: remote) ? host.name : nil
        }
    }

    private func prepareDeletion(_ key: ManagedKey) {
        let revision = workspace.hostRevision
        busy = true
        Task {
            defer { if workspace.hostRevision == revision { busy = false } }
            do {
                try await workspace.managementHosts(revision: revision)
                guard workspace.hostRevision == revision else { return }
                let references = HostReferenceList.ordered(referencedHosts(for: key))
                if references.isEmpty { deleting = key }
                else { message = L("请先修改引用此密钥的主机：\(references.joined(separator: L("、")))。") }
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func delete(_ key: ManagedKey) {
        let revision = workspace.hostRevision
        busy = true
        message = nil
        Task {
            do {
                try await workspace.removeKey(key.name, revision: revision)
                await load(revision: revision)
                guard workspace.hostRevision == revision else { return }
                message = L("已删除受管密钥「\(key.name)」。")
            } catch let error as DaemonError where error.kind == .resultUnknown {
                await load(revision: revision)
                guard workspace.hostRevision == revision else { return }
                message = L("结果待确认。\(error.message)")
            } catch {
                await load(revision: revision)
                guard workspace.hostRevision == revision else { return }
                message = error.localizedDescription
            }
        }
    }

    private var editor: some View {
        let source = draft?.source
        return VStack(alignment: .leading, spacing: 8) {
            Text(source == nil && draft?.peerPath == nil ? L("生成受管密钥") : L("复制到受管密钥目录")).font(.headline)
            if draft?.peerPath != nil {
                TextField(L("远程服务上的私钥绝对路径"), text: Binding(get: { draft?.peerPath ?? "" }, set: { draft?.peerPath = $0 }))
                    .accessibilityIdentifier("key-peer-path")
            }
            if let source {
                Text(source.path).font(.caption.monospaced()).textSelection(.enabled)
                Text(L("保留原文件。")).font(.caption).foregroundStyle(.secondary)
            }
            TextField(L("密钥名称"), text: Binding(get: { draft?.name ?? "" }, set: { draft?.name = $0 }))
                .accessibilityIdentifier("key-name")
            if source == nil && draft?.peerPath == nil {
                TextField(L("备注（可选）"), text: Binding(get: { draft?.comment ?? "" }, set: { draft?.comment = $0 }))
                    .accessibilityIdentifier("key-comment")
                Picker(L("生成算法"), selection: Binding(get: { draft?.algorithm }, set: { draft?.algorithm = $0 })) {
                    Text(defaultAlgorithm.map { L("默认（\($0.label)）") } ?? L("daemon 默认")).tag(KeyAlgorithm?.none)
                    ForEach(KeyAlgorithm.allCases, id: \.self) { algorithm in Text(algorithm.label).tag(Optional(algorithm)) }
                }
                .accessibilityIdentifier("key-algorithm")
            }
            HStack {
                Spacer()
                Button(L("取消")) { draft = nil }.accessibilityIdentifier("key-cancel")
                Button(source == nil && draft?.peerPath == nil ? L("生成") : L("复制")) { submit() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!loaded || draft?.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)
                    .accessibilityIdentifier("key-submit")
            }
        }
        .disabled(busy)
        .padding(10)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
    }

    private func load(revision: UUID?) async {
        busy = true
        defer { if workspace.hostRevision == revision { busy = false } }
        do {
            async let listing = workspace.managedKeys(revision: revision)
            async let algorithm = workspace.defaultKeyAlgorithm(revision: revision)
            let snapshot = try await (listing, algorithm)
            guard workspace.hostRevision == revision, workspace.canManageKeys else { return }
            (keys, defaultAlgorithm) = snapshot
            loaded = true
        } catch {
            guard workspace.hostRevision == revision, !Task.isCancelled else { return }
            loaded = false
            message = error.localizedDescription
        }
    }

    private func submit() {
        guard let draft, !busy, loaded else { return }
        let revision = workspace.hostRevision
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let write: ManagedKey.Write
        if let peer = draft.peerPath {
            guard workspace.remoteServiceName != nil, !peer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            write = .copy(.init(sourcePath: peer, name: name))
        } else if let source = draft.source {
            guard workspace.remoteServiceName == nil else { return }
            write = .copy(.init(sourcePath: source.path, name: name))
        } else {
            write = .generate(.init(name: name, comment: draft.comment.isEmpty ? nil : draft.comment,
                                    algorithm: draft.algorithm))
        }
        busy = true
        message = nil
        Task {
            let scoped = draft.source?.startAccessingSecurityScopedResource() == true
            defer {
                if scoped { draft.source?.stopAccessingSecurityScopedResource() }
                if workspace.hostRevision == revision { busy = false }
            }
            do {
                let key = try await workspace.writeKey(write, revision: revision)
                guard workspace.hostRevision == revision else { return }
                self.draft = nil
                selectedKey = key.name
                message = L("已保存受管密钥「\(key.name)」。")
                await load(revision: revision)
            } catch {
                guard workspace.hostRevision == revision else { return }
                if let error = error as? DaemonError, error.kind == .resultUnknown {
                    self.draft = nil
                    await load(revision: revision)
                }
                message = error.localizedDescription
            }
        }
    }
}
