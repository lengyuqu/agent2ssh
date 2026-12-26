import SwiftUI

struct SnippetRunRequest: Encodable, Sendable, Equatable {
    let name: String
    let hosts: [String]
    let params: [String: String]
    let preview: Bool
    let expectedSnippet: Snippet?
    let source = "native"
    var force = false
    var expectedRoutes: [RemoteEditorRoutePayload]? = nil
}

struct SnippetResolution: Decodable, Sendable {
    let snippet: Snippet
    let command: String
}

struct SnippetRunResult: Decodable, Sendable {
    let runId: UUID
    let result: ExecMultiBatchResult
}

struct SnippetRunSheet: View {
    let workspace: Workspace
    let snippet: Snippet
    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var params: [String: String] = [:]
    @State private var revision: UUID?
    @State private var command: String?
    @State private var expected: Snippet?
    @State private var previewRequest: SnippetRunRequest?
    @State private var previewRoute: SharedHostRoute?
    @State private var force = false
    @State private var result: SnippetRunResult?
    @State private var busy = false
    @State private var submitted = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(snippet.name).font(.title2.bold())
            if let service = workspace.remoteServiceName {
                Text(L("远程服务 · \(service)")).font(.caption).foregroundStyle(.secondary)
            }
            Picker(L("主机"), selection: $host) {
                Text(L("请选择")).tag("")
                ForEach(workspace.hosts, id: \.name) { Text($0.name).tag($0.name) }
            }
            .disabled(busy || submitted)
            .accessibilityIdentifier("snippet-run-host")
            if let route = workspace.sharedHostRoute(host) {
                Text(route.host.address).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            if workspace.remoteServiceName == nil {
                Toggle(L("强制（force）"), isOn: $force).disabled(busy || submitted)
                    .help(L("默认关闭。不要用它绕过应有人工审批的策略；开启后仍受服务端校验与审计约束。"))
                    .onChange(of: force) { _, _ in invalidate() }
            }
            ForEach(Array((snippet.params ?? []).enumerated()), id: \.offset) { _, param in
                TextField(param.name + (param.required ? " *" : ""), text: Binding(
                    get: { params[param.name] ?? "" }, set: { params[param.name] = $0; invalidate() }))
                    .help(param.description ?? "").disabled(busy || submitted)
            }
            if let command {
                Text(command).font(.caption.monospaced()).textSelection(.enabled)
                    .accessibilityIdentifier("snippet-run-resolved-command")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let result {
                ForEach(result.result.results, id: \.host) { row in
                    VStack(alignment: .leading) {
                        Text(row.host).fontWeight(.medium)
                        if let result = row.result {
                            Text(L("退出码 \(result.exitCode.map(String.init) ?? "?")"))
                            Text(result.stdout).font(.caption.monospaced()).textSelection(.enabled)
                            Text(result.stderr).font(.caption.monospaced()).foregroundStyle(.orange)
                        }
                        if let error = row.error { Text(error).foregroundStyle(.orange) }
                        if let evidence = row.errorDetails { ExecutionFailureEvidenceView(evidence: evidence) }
                    }
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.orange) }
            HStack {
                if busy {
                    ProgressView().controlSize(.small)
                    Text(L("等待服务确认…")).font(.caption).foregroundStyle(.secondary)
                }
                if workspace.remoteServiceName != nil { RemoteApprovalLink(workspace: workspace) }
                Spacer()
                Button(L("关闭")) { dismiss() }.disabled(busy)
                Button(L("预览")) { preview() }.disabled(busy || !valid || submitted)
                    .accessibilityIdentifier("snippet-run-preview")
                Button(L("执行")) { run() }
                    .accessibilityIdentifier("snippet-run-submit")
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || !valid || !previewIsCurrent || submitted)
            }
        }.padding(20).frame(width: 500)
            .interactiveDismissDisabled(busy)
            .onAppear {
                revision = workspace.hostRevision
                host = workspace.selected ?? ""
                for param in snippet.params ?? [] {
                    if let value = param.default { params[param.name] = value }
                }
            }
            .onChange(of: host) { _, _ in invalidate() }
    }

    private var currentPreviewRequest: SnippetRunRequest {
        SnippetRunRequest(name: snippet.name, hosts: [host], params: params, preview: true,
                          expectedSnippet: snippet, force: force)
    }

    private var previewIsCurrent: Bool {
        expected != nil && previewRequest == currentPreviewRequest &&
            previewRoute.map(routeIsCurrent) == true
    }

    private func routeIsCurrent(_ route: SharedHostRoute) -> Bool {
        workspace.sharedHostRoute(host).map(RemoteEditorRoutePayload.init)
            == RemoteEditorRoutePayload(route: route)
    }

    private var valid: Bool {
        workspace.supportsShared("snippets.params") && revision == workspace.hostRevision &&
            workspace.sharedHostRoute(host) != nil &&
            (snippet.params ?? []).allSatisfy { parameter in
                !parameter.required || parameter.default != nil || params[parameter.name]?.isEmpty == false
            }
    }

    private func invalidate() {
        command = nil
        expected = nil
        previewRequest = nil
        previewRoute = nil
    }

    private func preview() {
        guard !busy, valid, let route = workspace.sharedHostRoute(host) else { return }
        busy = true
        error = nil
        invalidate()
        let request = currentPreviewRequest
        let revision = revision
        Task {
            defer { busy = false }
            do {
                let preview = try await workspace.sharedPost(SnippetResolution.self, "/snippets/run",
                    capability: "snippets.params", revision: revision, body: request)
                guard revision == workspace.hostRevision, request == currentPreviewRequest,
                      routeIsCurrent(route) else {
                    error = L("主机连接配置已变化，请重新选择目标。")
                    return
                }
                expected = preview.snippet
                command = preview.command
                previewRequest = request
                previewRoute = route
            } catch { self.error = error.localizedDescription }
        }
    }

    private func run() {
        guard let expected, let route = previewRoute, !busy, !submitted, valid, previewIsCurrent else { return }
        let request = SnippetRunRequest(name: snippet.name, hosts: [host], params: params, preview: false,
                                        expectedSnippet: expected, force: force,
                                        expectedRoutes: workspace.remoteServiceName == nil ? nil :
                                            [RemoteEditorRoutePayload(route: route)])
        let revision = revision
        busy = true
        submitted = true
        Task {
            defer { busy = false }
            do {
                try await workspace.verifySharedHostRoutes([route], revision: revision)
                result = try await workspace.sharedPost(SnippetRunResult.self, "/snippets/run",
                    capability: "snippets.params", revision: revision, body: request, timeout: 600)
            } catch { self.error = error.localizedDescription }
        }
    }
}
