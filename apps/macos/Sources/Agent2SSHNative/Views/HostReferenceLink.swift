import SwiftUI

/// A reference points at a host in one service. Never resolve a key path
/// belonging to a registered service using this Mac's home or symlinks.
enum HostReferenceSource {
    case tunnel(ForwardRule)
    case proxy(HostProxy)
    case key(ManagedKey)

    func matches(_ route: SharedHostRoute, remote: Bool) -> Bool {
        switch self {
        case .tunnel(let rule): return rule.host == route.host.name
        case .proxy(let proxy):
            return route.host.proxyId == proxy.id && route.proxies.contains(proxy)
        case .key(let key):
            return Self.keyMatches(key, path: route.host.keyPath, remote: remote)
        }
    }

    static func keyMatches(_ key: ManagedKey, path: String?, remote: Bool) -> Bool {
        guard let path, !path.isEmpty else { return false }
        return remote ? path.utf8.elementsEqual(key.privatePath.utf8) : key.matches(path: path)
    }

    @MainActor
    func stillExists(in workspace: Workspace, revision: UUID) async throws -> Bool {
        switch self {
        case .tunnel(let rule):
            let current = try await workspace.tunnels.rulesForBatch(revision: revision)
            return current.contains(rule)
        case .proxy:
            // verifySharedHostRoutes checks the referenced proxy as part of the SSH route.
            return true
        case .key(let key):
            let current = try await workspace.managedKeys(revision: revision)
            return current.contains {
                $0.id == key.id && $0.privatePath.utf8.elementsEqual(key.privatePath.utf8) &&
                    $0.publicKey == key.publicKey && $0.createdAt == key.createdAt
            }
        }
    }
}

@MainActor
struct HostReferenceTarget {
    let alias: String
    let source: HostReferenceSource
    let revision: UUID?
    private let instance: UUID
    private let route: SharedHostRoute?

    init(workspace: Workspace, alias: String, source: HostReferenceSource) {
        self.alias = alias
        self.source = source
        revision = workspace.hostRevision
        instance = workspace.instanceToken
        route = workspace.sharedHostRoute(alias)
    }

    func matches(_ workspace: Workspace) -> Bool {
        guard workspace.isPresentedService, workspace.available, instance == workspace.instanceToken,
              revision != nil, revision == workspace.hostRevision, let route,
              let current = workspace.sharedHostRoute(alias),
              route.profiles == current.profiles, route.proxies == current.proxies,
              workspace.hosts.contains(where: { $0.name == alias }),
              source.matches(current, remote: workspace.remoteServiceName != nil) else { return false }
        if case .tunnel(let rule) = source { return workspace.tunnels.rules.contains(rule) }
        return true
    }

    func locate(in workspace: Workspace) async throws -> Bool {
        guard matches(workspace), let revision, let route else { return false }
        let request = UUID()
        workspace.hostReferenceRequest = request
        defer {
            if workspace.hostReferenceRequest == request { workspace.hostReferenceRequest = nil }
        }
        guard try await source.stillExists(in: workspace, revision: revision) else { return false }
        try Task.checkCancellation()
        try await workspace.verifySharedHostRoutes([route], revision: revision, strict: true)
        guard !Task.isCancelled, workspace.hostReferenceRequest == request, matches(workspace) else { return false }
        return workspace.navigateToInspectedHost(alias, openTerminal: false, expectedRoute: route)
    }
}

struct HostReferenceLink: View {
    let workspace: Workspace
    let alias: String
    let source: HostReferenceSource
    let identifier: String
    var onLocated: (() -> Void)? = nil
    @State private var operation: Task<Void, Never>?
    @State private var failure: String?

    var body: some View {
        let target = HostReferenceTarget(workspace: workspace, alias: alias, source: source)
        let available = target.matches(workspace)
        let unavailable = L("主机引用或服务已变化，请刷新后重试。")
        VStack(alignment: .leading, spacing: 2) {
            Button {
                failure = nil
                operation = Task { @MainActor in
                    defer { operation = nil }
                    do {
                        if try await target.locate(in: workspace) { onLocated?() }
                        else if !Task.isCancelled { failure = unavailable }
                    } catch {
                        if !Task.isCancelled { failure = unavailable }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(alias).lineLimit(1).truncationMode(.middle)
                    if operation != nil { ProgressView().controlSize(.mini) }
                    else { Image(systemName: available ? "arrow.up.forward" : "exclamationmark.circle") }
                }
            }
            .buttonStyle(.link)
            .disabled(operation != nil || !available)
            .help(available ? L("定位主机") + " · " + alias : unavailable)
            .accessibilityIdentifier(identifier)
            if let failure {
                Text(failure).font(.caption2).foregroundStyle(.orange)
                    .accessibilityIdentifier(identifier + "-error")
            }
        }
        .onDisappear { operation?.cancel() }
    }
}

struct HostReferenceList: View {
    let workspace: Workspace
    let aliases: [String]
    let source: HostReferenceSource
    let identifier: String
    var onLocated: (() -> Void)? = nil
    @State private var expanded = false

    static func ordered(_ names: [String]) -> [String] {
        Set(names).sorted {
            let order = $0.localizedStandardCompare($1)
            return order == .orderedSame ? $0 < $1 : order == .orderedAscending
        }
    }

    var body: some View {
        let names = Self.ordered(aliases)
        if names.isEmpty {
            Text(L("暂无主机引用")).font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier(identifier + "-empty")
        } else {
            VStack(alignment: .leading, spacing: 4) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 114), alignment: .leading)], alignment: .leading) {
                    ForEach(names.prefix(expanded ? names.count : 5), id: \.self) { name in
                        HostReferenceLink(workspace: workspace, alias: name, source: source,
                                          identifier: identifier + "-item-" + name, onLocated: onLocated)
                    }
                }
                if names.count > 5 {
                    Button(expanded ? L("收起引用主机") : L("展开全部引用主机") + " (\(names.count))") {
                        expanded.toggle()
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier(identifier + "-expand")
                }
            }
            .font(.caption)
        }
    }
}
