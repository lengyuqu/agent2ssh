import SwiftUI

enum OperationDetailsDestination: Identifiable {
    case risk(command: String?, host: String?)
    case file(host: String?, path: String?)
    case snippet(Snippet)

    var id: String {
        switch self {
        case .risk: "risk"
        case .file: "file"
        case .snippet: "snippet"
        }
    }

    @MainActor @ViewBuilder func view(in workspace: Workspace) -> some View {
        switch self {
        case .risk(let command, let host): RiskCheckSheet(workspace: workspace, command: command, host: host)
        case .file(let host, let path): FilePropertiesSheet(workspace: workspace, host: host, path: path)
        case .snippet(let snippet): SnippetRunSheet(workspace: workspace, snippet: snippet)
        }
    }
}

struct RiskCheckSheet: View {
    let workspace: Workspace
    let revision: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var command: String
    @State private var host: String
    @State private var busy = false
    @State private var result: RiskCheckResult?
    @State private var error: String?

    init(workspace: Workspace, command: String? = nil, host: String? = nil) {
        self.workspace = workspace
        revision = workspace.hostRevision
        _command = State(initialValue: command ?? "")
        _host = State(initialValue: host ?? "")
    }

    private var ready: Bool { workspace.available && revision != nil && revision == workspace.hostRevision }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("命令风险检查")).font(.title2.bold())
            if let service = workspace.remoteServiceName {
                Text(L("远程服务 · \(service)")).font(.caption).foregroundStyle(.secondary)
            }
            Picker(L("主机"), selection: $host) {
                Text(L("不指定主机")).tag("")
                ForEach(workspace.hosts) { Text($0.name).tag($0.name) }
            }
            .accessibilityIdentifier("risk-check-host")
            TextEditor(text: $command)
                .font(.body.monospaced())
                .frame(minHeight: 100)
                .border(.quaternary)
                .accessibilityLabel(L("命令"))
                .accessibilityIdentifier("risk-check-command")
            if let result {
                VStack(alignment: .leading) {
                    LabeledContent(L("风险等级"), value: ReviewLabels.risk(result.riskLevel))
                    if let rule = result.matchedRule {
                        LabeledContent(L("匹配规则"), value: rule)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("risk-check-result")
            }
            if let error { Text(error).foregroundStyle(.orange) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(L("关闭")) { dismiss() }
                Button(L("检查风险")) { Task { await check() } }.buttonStyle(.borderedProminent)
                    .disabled(busy || !ready || command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || (!host.isEmpty && !workspace.hosts.contains { $0.name == host }))
                    .accessibilityIdentifier("risk-check-submit")
            }
        }
        .padding(20).frame(width: 480)
        .onChange(of: command) { clear() }
        .onChange(of: host) { clear() }
        .onChange(of: workspace.hostRevision) { clear() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("risk-check-sheet")
    }

    private func clear() {
        result = nil
        error = nil
    }

    private func check() async {
        guard ready, !busy else { return }
        let request = RiskCheckRequest(command: command, host: host.isEmpty ? nil : host)
        busy = true
        clear()
        defer { busy = false }
        do {
            let reply = try await workspace.checkRisk(request)
            guard ready, request.command == command, (request.host ?? "") == host else { return }
            result = reply
        } catch {
            guard ready, request.command == command, (request.host ?? "") == host else { return }
            self.error = error.localizedDescription
        }
    }
}

struct FilePropertiesRequest: Encodable, Sendable {
    let host: String
    let path: String
    let source = "native"
}

private struct FileProperties: Decodable {
    let path: String
    let fileType: String
    var size: UInt64?
    let permissions: String
    var uid: UInt32?
    var gid: UInt32?
    var owner: String?
    var group: String?
    var modifiedAt: String?
    var linkTarget: String?
    var linkDangling: Bool?
    var linkError: String?

    init(stat: SftpAdvancedStat) {
        path = stat.metadata.path
        fileType = stat.metadata.fileType
        size = stat.target?.size
        permissions = stat.metadata.permissions
        uid = stat.target?.uid
        gid = stat.target?.gid
        modifiedAt = stat.target?.modifiedUnix.map { Date(timeIntervalSince1970: TimeInterval($0)).formatted() }
        linkTarget = stat.metadata.linkTarget
        linkDangling = stat.metadata.linkDangling
        linkError = stat.metadata.linkError
    }
}

struct FilePropertiesSheet: View {
    let workspace: Workspace
    let revision: UUID?
    let attachedPane: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var host: String
    @State private var path: String
    @State private var busy = false
    @State private var result: FileProperties?
    @State private var error: String?

    init(workspace: Workspace, host: String? = nil, path: String? = nil) {
        self.workspace = workspace
        revision = workspace.hostRevision
        let pane = workspace.remoteServiceName == nil ? nil : workspace.terminal
        attachedPane = pane?.id
        _host = State(initialValue: pane?.host ?? host ?? "")
        _path = State(initialValue: path ?? "")
    }

    private var ready: Bool {
        workspace.available && revision != nil && revision == workspace.hostRevision
            && (workspace.remoteServiceName == nil || attachedPane == workspace.terminal?.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("远端文件属性")).font(.title2.bold())
            if let service = workspace.remoteServiceName {
                Text(L("远程服务 · \(service)")).font(.caption).foregroundStyle(.secondary)
                LabeledContent(L("主机"), value: host)
            } else {
                Picker(L("主机"), selection: $host) {
                    Text(L("请选择")).tag("")
                    ForEach(workspace.hosts) { Text($0.name).tag($0.name) }
                }
                .accessibilityIdentifier("file-properties-host")
            }
            TextField(L("远端路径"), text: $path)
                .font(.body.monospaced())
                .accessibilityIdentifier("file-properties-path")
            if let result { details(result) }
            if let error { Text(error).foregroundStyle(.orange) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                RemoteApprovalLink(workspace: workspace)
                Spacer()
                Button(L("关闭")) { dismiss() }
                Button(L("读取属性")) { Task { await fetch() } }.buttonStyle(.borderedProminent)
                    .disabled(!ready || busy || path.isEmpty || workspace.sharedHostRoute(host) == nil)
                    .accessibilityIdentifier("file-properties-submit")
            }
        }
        .padding(20).frame(width: 510)
        .onChange(of: path) { clear() }
        .onChange(of: host) { clear() }
        .onChange(of: workspace.hostRevision) { clear() }
        .onChange(of: workspace.terminal?.id) { if attachedPane != nil { clear() } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("file-properties-sheet")
    }

    private func details(_ properties: FileProperties) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent(L("路径")) { Text(properties.path).textSelection(.enabled) }
            LabeledContent(L("类型"), value: properties.fileType)
            LabeledContent(L("权限"), value: properties.permissions)
            if let size = properties.size { LabeledContent(L("大小"), value: size.formatted()) }
            if let owner = properties.owner ?? properties.uid.map(String.init) { LabeledContent(L("所有者"), value: owner) }
            if let group = properties.group ?? properties.gid.map(String.init) { LabeledContent(L("分组"), value: group) }
            if let date = properties.modifiedAt { LabeledContent(L("修改时间"), value: date) }
            if let target = properties.linkTarget { LabeledContent(L("链接目标"), value: target) }
            if properties.linkDangling == true { Text(L("链接目标不存在")).foregroundStyle(.orange) }
            if let error = properties.linkError { Text(error).foregroundStyle(.orange) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("file-properties-result")
    }

    private func clear() {
        result = nil
        error = nil
    }

    private func fetch() async {
        guard ready, !busy, !path.isEmpty, let route = workspace.sharedHostRoute(host) else { return }
        let expectedPath = path
        let expectedHost = host
        let routePayload = RemoteEditorRoutePayload(route: route)
        busy = true
        clear()
        defer { busy = false }
        do {
            try await workspace.verifySharedHostRoutes([route], revision: revision)
            guard ready, path.utf8.elementsEqual(expectedPath.utf8), host == expectedHost else { return }
            let properties: FileProperties
            if workspace.remoteServiceName != nil {
                guard let pane = workspace.terminal, pane.id == attachedPane, pane.host == expectedHost,
                      pane.canUseFiles, pane.files.revision == revision, let attachment = pane.files.sessionID
                else { throw DaemonError(message: L("需要已连接的终端窗格")) }
                let encodedHost = DaemonSettings.pathSegment(expectedHost)
                let response = try await workspace.sharedPost(SftpStatReply.self,
                    "/sftp/terminal/\(attachment.uuidString)/advanced?host=\(encodedHost)",
                    capability: "sftp.terminal.advanced", revision: revision,
                    body: SftpAdvancedRequest(operation: .stat, paths: [expectedPath], expectedRoute: routePayload))
                guard ready, workspace.terminal?.files.sessionID == attachment,
                      response.entries.count == 1, let stat = response.entries.first
                else { throw DaemonError(message: L("文件目标已变化，请重新读取属性。")) }
                properties = FileProperties(stat: stat)
            } else {
                properties = try await workspace.sharedPost(FileProperties.self, "/sftp/metadata",
                    capability: "sftp.metadata", revision: revision,
                    body: FilePropertiesRequest(host: expectedHost, path: expectedPath))
            }
            guard ready, path.utf8.elementsEqual(expectedPath.utf8), host == expectedHost,
                  workspace.sharedHostRoute(expectedHost).map(RemoteEditorRoutePayload.init) == routePayload else { return }
            result = properties
        } catch {
            guard ready, path.utf8.elementsEqual(expectedPath.utf8), host == expectedHost else { return }
            self.error = error.localizedDescription
        }
    }
}
